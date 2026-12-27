import ChatClientKit
import Foundation
import KWWKAgent
import KWWKAI
import Storage

/// FlowDown's tools on kwwk: one `AgentTool` per tool of the request-time `ModelToolSet`, run one call at a time behind
/// today's approval rule, answering the model with the texts `ConversationSession.performToolCall` sends today. Nothing
/// uses it until the kwwk path is switched on.
///
/// - Definitions: the set's own (with today's `reason` parameter) through `KWWKToolConversion`. Pass `definitions` to
///   `KWWKModelFactory.provider`, which marks only declared strict tools (MCP tools) strict while keeping built-in tools
///   at `strict: false`.
/// - A call kwwk runs: `beforeToolCall` asks for approval as today (`ModelToolAuthorization.needsApproval`, the same
///   card); `execute` strips `reason`, runs the tool with the session's context and maps its output.
/// - A call kwwk answers on its own: kwwk checks what today never checks (the name matched exactly, the arguments a
///   JSON object that passes the schema, one call per id) and answers those calls with its own text. `afterToolCall`
///   runs such a call as today instead — the name matched without case, the tool left to judge its arguments — and
///   replaces kwwk's text, so the model reads what it reads today (`No tool named …` for a name no tool has).
/// - Results: one text block with today's model text, then the images and audio the call returned, which kwwk sends in
///   its carrier after the results (PM decision 1); the text today sends with those files (an audio caption, a
///   skipped-file note) goes on new lines of the text block (`KWWKProjectionBridge.addingFiles`). `Outcome.modelText` is
///   the text to keep without those lines, which a later request adds again from the files, as `groupReplay` does.
/// - One call at a time (`ToolExecutionMode.sequential`), as today; the approval gate holds one call only.
/// - `maxTurns` is today's 64 rounds; `reachedRoundLimit` and `isRoundLimitReply` let the session write today's hint
///   instead of kwwk's error reply.
final class KWWKToolBridge: @unchecked Sendable {
    /// What a call came to, for the session to show and store: today's tool row (state and message) and the files
    /// today's attachment holder keeps.
    struct Outcome: @unchecked Sendable {
        enum Kind: Equatable, Sendable {
            case succeeded, failed, denied, cancelled
            /// A name no offered tool has.
            case unknownTool
            /// A call after the run was cancelled, never started (today it gets no row; a later request sends "." for it).
            case notRun
        }

        let toolCallId: String
        /// The name the model called.
        let toolName: String
        /// The tool's display name; nil when no offered tool has the name.
        let interfaceName: String?
        let kind: Kind
        /// What today's row shows (`toolStatus.message`), in the app language.
        let message: String
        /// The result's text as today's row stores it (`performToolCall`'s model text), without the notes of returned files:
        /// what the conversation keeps, since a later request adds the notes again from the files (`groupReplay`).
        let modelText: String
        /// The images and audio the model gets, after the text.
        let media: [KWWKAI.ToolResultBlock]
        /// The files the call returned, as today's holder row keeps them.
        let attachments: [RichEditorView.Object.Attachment]
        /// The text today sends with those files (an audio caption, a skipped-file note), on lines after `modelText`.
        var notes: [String] = []

        /// `ToolCallState` of today's row.
        var state: Int { kind == .succeeded ? ToolCallState.succeeded : ToolCallState.failed }
        var isError: Bool { kind != .succeeded }
        /// What the model reads: `modelText`, then the notes, each on its own line.
        var sentText: String { KWWKProjectionBridge.toolResultText(modelText, notes: notes) }
        var content: [KWWKAI.ToolResultBlock] { [.text(KWWKAI.TextContent(text: sentText))] + media }
    }

    /// Today's `ConversationSession.toolRoundLimit`: kwwk stops before the request after 64 turns with calls.
    static let maxTurns = ConversationSession.toolRoundLimit

    let toolSet: ModelToolSet
    let context: ModelToolContext
    let capabilities: Set<ModelCapabilities>
    let gate: ModelToolApprovalGate
    /// The text shown while a returned audio clip is transcoded.
    let progress: @Sendable (String) -> Void

    private let lock = NSLock()
    /// Calls `beforeToolCall` took and `afterToolCall` has not seen yet: kwwk did not answer them on its own.
    private var taken: Set<String> = []
    private var outcomes: [String: Outcome] = [:]

    /// `toolSet` is the request's (`ModelToolsManager.makeToolSet()` when tools are on), `context` what today's session
    /// passes to `ModelTool.execute`, `capabilities` the chat model's (they decide how returned files are sent), `gate`
    /// the session's `toolApprovalGate`.
    init(toolSet: ModelToolSet, context: ModelToolContext, capabilities: Set<ModelCapabilities>, gate: ModelToolApprovalGate, progress: @escaping @Sendable (String) -> Void = { _ in }) {
        self.toolSet = toolSet
        self.context = context
        self.capabilities = capabilities
        self.gate = gate
        self.progress = progress
    }

    // MARK: Agent

    /// The request's tool definitions, for `KWWKModelFactory.provider` (MCP strictness); nil when no tool is on.
    var definitions: [ChatRequestBody.Tool]? { toolSet.definitions }

    /// One `AgentTool` per tool, in the set's order: the function name, the display name as label, the definition sent today.
    var tools: [AgentTool] {
        let pairs = toolSet.toolDefinitions
        let converted = KWWKToolConversion.tools(from: pairs.map(\.definition))
        return zip(pairs, converted).map { pair, definition in
            AgentTool(name: definition.name, label: pair.tool.interfaceName, description: definition.description, parameters: definition.parameters) { [self] id, args, cancellation, _ in
                let outcome = await execute(ToolRequest(id: id, name: definition.name, args: Self.text(of: args)), cancellation: cancellation)
                return AgentToolResult(content: outcome.content)
            }
        }
    }

    /// Puts the tools and hooks on agent options (`KWWKModelFactory.agentOptions`): the tools, one call at a time, today's
    /// round limit, the approval before a call and today's handling of the calls kwwk answers on its own after it.
    func install(into options: inout AgentOptions) {
        options.initialState.tools = tools
        options.toolExecution = .sequential
        options.maxTurns = Self.maxTurns
        options.beforeToolCall = { [self] context, cancellation in await beforeToolCall(context, cancellation: cancellation) }
        options.afterToolCall = { [self] context, cancellation in await afterToolCall(context, cancellation: cancellation) }
    }

    /// What the call with `id` came to; the latest one for a repeated id. Set before kwwk's `toolExecutionEnd` for it.
    func outcome(for id: String) -> Outcome? { lock.withLock { outcomes[id] } }

    /// The tool a call by `name` runs, as today resolves it (exact name first, then without case); nil for none.
    func tool(named name: String) -> (any ModelTool)? { toolSet.resolve(ToolRequest(id: "lookup", name: name, args: "{}"))?.tool }

    // MARK: Round Limit

    /// Whether a run stopped at `maxTurns` with calls still coming: today's turn then ends with `roundLimitHint`.
    static func reachedRoundLimit(_ summary: AgentRunSummary) -> Bool { summary.reachedMaxTurns }

    /// Today's hint for a turn stopped at the round limit.
    static var roundLimitHint: String { ConversationSession.roundLimitHint(maxTurns) }

    /// The reply kwwk adds when it stops at `maxTurns` (no content, stop reason error, "Maximum turn limit (64) reached").
    /// It is not a reply today: the session writes `roundLimitHint` instead and keeps this out of the transcript, or
    /// FlowDown's `convertToLlm` would send it as an error reply.
    static func isRoundLimitReply(_ message: KWWKAI.Message) -> Bool {
        guard case let .assistant(reply) = message else { return false }
        return reply.stopReason == .error && reply.content.isEmpty && reply.errorMessage == "Maximum turn limit (\(maxTurns)) reached"
    }

    // MARK: Hooks

    /// A call kwwk is about to run: today's approval. A denied call is answered with today's text; one the user cancelled
    /// while asked, or one after the run was cancelled, with today's cancelled text or ".".
    func beforeToolCall(_ context: BeforeToolCallContext, cancellation: CancellationHandle?) async -> BeforeToolCallResult? {
        let call = context.toolCall
        lock.withLock { _ = taken.insert(call.id) }
        let request = ToolRequest(id: call.id, name: call.name, args: Self.text(of: context.args))
        let refused: Outcome?
        if Self.isCancelled(cancellation) {
            refused = notRun(request)
        } else if let resolved = toolSet.resolve(request) {
            refused = await approve(resolved, request: request, cancellation: cancellation)
        } else {
            refused = unknownTool(request)
        }
        guard let refused else { return nil }
        record(refused)
        return BeforeToolCallResult(block: true, reason: refused.sentText)
    }

    /// After every call: the flag of a call kwwk ran; for a call kwwk answered on its own, today's handling of it.
    func afterToolCall(_ context: AfterToolCallContext, cancellation: CancellationHandle?) async -> AfterToolCallResult? {
        let call = context.toolCall
        let ours = lock.withLock { taken.remove(call.id) != nil }
        if ours {
            guard let outcome = outcome(for: call.id) else { return nil }
            return AfterToolCallResult(isError: outcome.isError)
        }
        let outcome = await answer(call, cancellation: cancellation)
        record(outcome)
        return AfterToolCallResult(content: outcome.content, isError: outcome.isError)
    }

    // MARK: Calls

    /// A call kwwk runs, after `beforeToolCall` let it through.
    private func execute(_ request: ToolRequest, cancellation: CancellationHandle?) async -> Outcome {
        let outcome: Outcome
        if let resolved = toolSet.resolve(request) {
            outcome = await run(resolved, request: request, cancellation: cancellation)
        } else {
            outcome = unknownTool(request)
        }
        record(outcome)
        return outcome
    }

    /// Today's whole call (`performToolCall`) for one kwwk answered on its own: the arguments as the model sent them,
    /// trimmed and an empty text rebuilt from the schema (`ToolCallArgumentRepair`), the tool by name without case, the
    /// approval, the run.
    private func answer(_ call: KWWKAI.ToolCall, cancellation: CancellationHandle?) async -> Outcome {
        let raw = ToolRequest(id: call.id, name: call.name, args: call.unparsedArguments ?? Self.text(of: call.arguments))
        let request = ToolCallArgumentRepair.normalize(request: raw, using: toolSet.definitions)
        if Self.isCancelled(cancellation) { return notRun(request) }
        guard let resolved = toolSet.resolve(request) else { return unknownTool(request) }
        if let refused = await approve(resolved, request: request, cancellation: cancellation) { return refused }
        return await run(resolved, request: request, cancellation: cancellation)
    }

    /// Today's approval: the card for the call through the gate when the tool needs it. Nil lets the call run.
    private func approve(_ call: ModelToolSet.Call, request: ToolRequest, cancellation: CancellationHandle?) async -> Outcome? {
        guard ModelToolAuthorization.needsApproval(call.tool) else { return nil }
        let approval = await ConversationSession.approvalRequest(for: call)
        let decision = await ask(approval, cancellation: cancellation)
        // Today checks for cancellation right after the gate: a card cancelled while open is a cancelled call.
        if Self.isCancelled(cancellation) { return cancelled(request, tool: call.tool) }
        guard decision == .approve else {
            return Outcome(
                toolCallId: request.id, toolName: request.name, interfaceName: call.tool.interfaceName, kind: .denied,
                message: ConversationSession.deniedToolCallMessage, modelText: ConversationSession.deniedToolCallModelText, media: [], attachments: [],
            )
        }
        return nil
    }

    /// The gate, cancelled with the run: an abort resolves the open card as denied, as cancelling today's task does.
    private func ask(_ approval: ModelToolApprovalRequest, cancellation: CancellationHandle?) async -> ModelToolApprovalDecision {
        let gate = gate
        let asking = Task { await gate.request(approval) }
        let registration = cancellation?.onCancel { _ in asking.cancel() }
        defer { registration?.cancel() }
        return await withTaskCancellationHandler { await asking.value } onCancel: { asking.cancel() }
    }

    /// Runs the tool with `reason` taken out, as today: its output, the files it returned, and the texts of today's row and
    /// result; a throw is today's failure text, a cancellation today's cancelled text.
    private func run(_ call: ModelToolSet.Call, request: ToolRequest, cancellation: CancellationHandle?) async -> Outcome {
        let tool = call.tool
        let arguments = call.arguments
        let toolContext = context
        do {
            let output = try await Self.cancellable(cancellation) { try await tool.execute(arguments, context: toolContext) }
            var attachments = ConversationSession.fileAttachments(output.files)
            var files: (media: [KWWKAI.ToolResultBlock], notes: [String]) = ([], [])
            var attachmentCount: Int?
            if !output.images.isEmpty || !output.audio.isEmpty {
                let media = await ConversationSession.toolOutputAttachments(output, toolName: tool.interfaceName, progress: progress)
                attachmentCount = media.count
                files = await KWWKProjectionBridge.toolResultFiles(media, capabilities: capabilities)
                attachments = media + attachments
            }
            let texts = ConversationSession.succeededToolCallTexts(output, attachmentCount: attachmentCount, interfaceName: tool.interfaceName, calledName: request.name)
            return Outcome(
                toolCallId: request.id, toolName: request.name, interfaceName: tool.interfaceName, kind: .succeeded, message: texts.shown,
                modelText: texts.modelText, media: files.media, attachments: attachments, notes: files.notes,
            )
        } catch {
            let kept = error as? ModelToolFilesKept
            let reason = kept?.reason ?? error
            if reason is CancellationError || reason is InferenceUserCancellationError || Task.isCancelled || Self.isCancelled(cancellation) {
                return cancelled(request, tool: tool, kept: kept)
            }
            return Outcome(
                toolCallId: request.id, toolName: request.name, interfaceName: tool.interfaceName, kind: .failed, message: error.localizedDescription,
                modelText: ConversationSession.failedToolCallModelText(error), media: [], attachments: ConversationSession.fileAttachments(kept?.files ?? []),
            )
        }
    }

    /// `kept` holds the files the tool had written for the user before it was stopped.
    private func cancelled(_ request: ToolRequest, tool: any ModelTool, kept: ModelToolFilesKept? = nil) -> Outcome {
        Outcome(
            toolCallId: request.id, toolName: request.name, interfaceName: tool.interfaceName, kind: .cancelled,
            message: ConversationSession.cancelledToolCallMessage,
            modelText: ConversationSession.cancelledToolCallText(kept: kept), media: [], attachments: ConversationSession.fileAttachments(kept?.files ?? []),
        )
    }

    private func unknownTool(_ request: ToolRequest) -> Outcome {
        logger.errorFile("[KWWK] unable to find tool for request: \(request.name)")
        return Outcome(
            toolCallId: request.id, toolName: request.name, interfaceName: nil, kind: .unknownTool,
            message: ConversationSession.unknownToolMessage(request.name), modelText: ConversationSession.unknownToolModelText(request.name), media: [], attachments: [],
        )
    }

    private func notRun(_ request: ToolRequest) -> Outcome {
        Outcome(
            toolCallId: request.id, toolName: request.name, interfaceName: tool(named: request.name)?.interfaceName, kind: .notRun,
            message: ConversationSession.cancelledToolCallMessage, modelText: KWWKRequestPasses.missingResultText, media: [], attachments: [],
        )
    }

    private func record(_ outcome: Outcome) {
        lock.withLock { outcomes[outcome.toolCallId] = outcome }
    }

    // MARK: Helpers

    private static func isCancelled(_ cancellation: CancellationHandle?) -> Bool { cancellation?.isCancelled == true }

    /// `work` in a task an abort cancels: kwwk's abort cancels its handle, not the calling task, and tools watch the task.
    private static func cancellable<T: Sendable>(_ cancellation: CancellationHandle?, _ work: @escaping @Sendable () async throws -> T) async throws -> T {
        let task = Task { try await work() }
        let registration = cancellation?.onCancel { _ in task.cancel() }
        defer { registration?.cancel() }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    /// kwwk's arguments as the JSON text a tool reads (`ModelToolArguments`): keys sorted, as `ModelToolReason.split`
    /// writes them.
    static func text(of value: JSONValue) -> String {
        let object = foundationValue(value)
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .fragmentsAllowed]) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    private static func foundationValue(_ value: JSONValue) -> Any {
        switch value {
        case .null: NSNull()
        case let .bool(flag): flag
        case let .int(number): number
        case let .double(number): number
        case let .string(text): text
        case let .array(items): items.map { foundationValue($0) }
        case let .object(members): members.mapValues { foundationValue($0) }
        }
    }
}

// MARK: - Request

extension KWWKRequestRewrite {
    /// Today sends a call's arguments as the model's text (trimmed) even when it is not a JSON object. kwwk keeps that
    /// text in `ToolCall.unparsedArguments` and sends `arguments` (`{}`) instead; this puts the text back into a chat
    /// completions body, by call id. The Responses provider has no body decorator, so there such a call still goes out
    /// as `{}`.
    static func restoringUnparsedArguments(in root: inout [String: Any], context: KWWKAI.Context) {
        var unparsed: [String: String] = [:]
        for case let .assistant(turn) in context.messages {
            for case let .toolCall(call) in turn.content {
                if let text = call.unparsedArguments { unparsed[call.id] = text.trimmingCharacters(in: .whitespacesAndNewlines) }
            }
        }
        guard !unparsed.isEmpty, var messages = root["messages"] as? [[String: Any]] else { return }
        for index in messages.indices {
            guard var calls = messages[index]["tool_calls"] as? [[String: Any]] else { continue }
            for position in calls.indices {
                guard let id = calls[position]["id"] as? String, let text = unparsed[id], var function = calls[position]["function"] as? [String: Any] else { continue }
                function["arguments"] = text
                calls[position]["function"] = function
            }
            messages[index]["tool_calls"] = calls
        }
        root["messages"] = messages
    }
}
