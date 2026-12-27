import ChatClientKit
import Foundation
import KWWKAI
import Storage

/// Builds kwwk's transcript from a conversation file's projection so that kwwk sends what `buildInitialRequestMessages`
/// sends from the rows today. It is the app's port of the test renderer `ConversationRequestRenderer`; nothing calls it
/// until the kwwk path is switched on.
///
/// Records → kwwk messages:
/// - system: the text of every system record plus their `sections` become the one `systemPrompt`, in today's order (the
///   stored prompts before the first sent message, then the sections, then later stored prompts), each trimmed and
///   joined with a blank line as `RequestSanitizer` joins system messages. `toolsAdded`/`toolsRemoved` become a
///   `.system(SystemMessage)` in place, so kwwk's tool declaration finds the tools already declared.
/// - user: one user message per attachment block (rendered by `ConversationAttachmentRenderer`, the session's own
///   rendering), then the text. A `fd.kind: "context"` block is the prefix the message was sent with; without one,
///   `fd.promptTimestamp` gets today's prefix when dynamic info is on and the context goes in the final user message.
///   Attachment holders of a replayed tool-call group are not sent as user messages.
/// - assistant with toolCall blocks and a `fd.toolCallGroup`: one assistant (text unless it is a placeholder, trimmed
///   thinking, the calls), then the results in call order. The images and audio the calls returned (the group's
///   holders) go inside the result of the call before them, so kwwk sends them in its one carrier message after the
///   results (PM decision 1): this replaces today's one user message per attachment. The text today sends with those
///   files (an audio caption, a skipped-file note) goes on new lines of that result's text (`addingFiles`).
/// - assistant with toolCall blocks and no group (`<row>.call`): per call, the call normalized against the current
///   tools, then its result.
/// - other assistants: skipped when the document is empty; a placeholder right before a replayed call sends only its
///   thinking; a reply with only thinking is sent as "Empty message.", as `refreshContentsFromDatabase` shows it. A turn
///   that ended in error or abort keeps its stop reason and error for `rewriteFailedTurns`.
/// - toolResult records are sent with their call only (the results after the call and before the next assistant).
///
/// Every assistant is stamped with the target model's api, provider and id: kwwk turns thinking from another model into
/// text, drops its signatures and re-encodes its tool-call ids. Thinking is signed `reasoning_content`, the field
/// today's request sends it in; `convertToLlm` removes it for models without `.preservedThinking`.
struct KWWKProjectionBridge {
    struct Output {
        var systemPrompt: String
        /// The parts `systemPrompt` joins, each as it is stored (untrimmed), in its order: today's request messages hold
        /// them as separate system messages, and today's size estimate counts them so (`KWWKContextPolicy`).
        var systemParts: [String] = []
        var messages: [KWWKAI.Message]
        /// Strictly 1:1 aligned with `messages`: the `.fdconv` entry ID each emitted message originated from, or `nil`
        /// for compaction summary messages.
        var entryIDs: [String?] = []
        /// The last same-model assistant message strictly after the latest compaction that reported positive prompt
        /// token usage (`input + cacheRead + cacheWrite > 0`), indexed into `messages`.
        var lastPostCompactionUsage: (messageIndex: Int, usage: PIUsage)?
        /// What the projection holds that kwwk's messages cannot carry, also logged. Empty for what FlowDown writes, except
        /// in the cases `Loss` names.
        var losses: [String]
        /// The non-system messages before the last user record's (its attachments, then its text): the earlier turns
        /// before the current user turn (`KWWKPromptCache.turnUserMessages`).
        var historyCount = 0
    }

    /// Kinds of what the bridge cannot carry, in `Output.losses`.
    enum Loss {
        static let toolCallExtraField = "tool call extra field"
        static let toolCallArguments = "tool call arguments"
        static let toolResultAttachment = "tool result attachment"
        static let message = "message"
    }

    /// `fd.kind` of the text block holding the context prefix a user message was sent with.
    static let contextBlockKind = "context"
    /// The signature kwwk reads a thinking block's text back from (`reasoning_content`), which today's request uses.
    static let reasoningSignature = "reasoning_content"

    /// Keys of a system record's `sections`, in the order today's request sends them after the stored prompt. A key
    /// FlowDown does not know goes after these, by name. A later record's value replaces an earlier one; null removes it.
    enum SystemSection {
        static let runtimeInfo = "runtimeInfo"
        static let toolGuidance = "toolGuidance"
        /// The timestamp block when the context goes in system messages (`ContextPlacement.systemMessages`).
        static let timestamp = "timestamp"
        static let order = [runtimeInfo, toolGuidance, timestamp]
    }

    /// The model the request goes to: its api, provider and id stamp every replayed assistant.
    var target: KWWKAI.Model
    var capabilities: Set<ModelCapabilities>
    var placement: ConversationSystemPromptBuilder.ContextPlacement = .finalUserMessage
    var includeDynamicSystemInfo = true
    /// The request's tool definitions: an empty call argument is rebuilt from the schema here, as `RequestSanitizer`
    /// rebuilds it for every request today.
    var tools: [ChatRequestBody.Tool]?
    /// The package's attachment bytes by `fd.file`.
    var attachmentData: (String) -> Data?
    /// For calls stored without a group: `ConversationSession.normalizeStoredToolRequest`.
    var normalizeLegacyCall: (ToolRequest) async -> ToolRequest = { await ConversationSession.normalizeStoredToolRequest($0) }
    /// Optional FlowDown model identifier used to match same-model post-compaction assistant usage.
    var modelID: ModelManager.ModelIdentifier?

    /// Whether `flowdown_script` is enabled in this request's tool set.
    var hasScriptTool: Bool {
        guard capabilities.contains(.tool) else { return false }
        let scriptToolName = MTFlowDownScriptTool.name
        return tools?.contains { tool in
            switch tool {
            case let .function(name, _, _, _): name == scriptToolName
            }
        } ?? false
    }

    /// The branch that ends at `leafId` (the active branch when nil).
    func convert(_ tree: ConversationTree, leafId: String? = nil) async -> Output {
        await convert(leafId.map { tree.projection(leafId: $0) } ?? tree.projection())
    }

    func convert(_ projection: ConversationTree.Projection) async -> Output {
        let run = Run(bridge: self, projection: projection)
        await run.convert()
        for loss in run.losses {
            logger.errorFile("[KWWK] not sent: \(loss)")
        }
        let turnStart = run.lastUserStart ?? run.output.count
        let historyCount = run.output[..<turnStart].count { if case .system = $0 { false } else { true } }
        assert(run.output.count == run.outputEntryIDs.count)
        return Output(
            systemPrompt: run.systemPrompt(),
            systemParts: run.systemParts(),
            messages: run.output,
            entryIDs: run.outputEntryIDs,
            lastPostCompactionUsage: run.lastPostCompactionUsage,
            losses: run.losses,
            historyCount: historyCount,
        )
    }
}

// MARK: - Conversion

private extension KWWKProjectionBridge {
    final class Run {
        let bridge: KWWKProjectionBridge
        /// The projection's messages in order alongside their owning entry; nil message stands for an entry with no
        /// message (it ends a "next record" look-up as a row would, and still lets us observe `context_edit` entries).
        let items: [(entry: ConversationEntry, message: ConversationJSON?)]
        let postCompactionEntryIds: Set<String>
        let entryIdsAfterErasure: Set<String>
        var output: [KWWKAI.Message] = []
        var outputEntryIDs: [String?] = []
        var lastPostCompactionUsage: (messageIndex: Int, usage: PIUsage)?
        var entryIDsAfterUsageAnchor: Set<String> = []
        var losses: [String] = []
        var leadingPrompts: [String] = []
        var laterPrompts: [String] = []
        var sections: [String: String] = [:]
        /// Holder messages by group, as indexes into `items`.
        var holders: [String: [Int]] = [:]
        var replayedGroups: Set<String> = []
        /// Where the messages of the last user record (not a holder, not a compaction summary) start in `output`.
        var lastUserStart: Int?

        init(bridge: KWWKProjectionBridge, projection: ConversationTree.Projection) {
            self.bridge = bridge
            postCompactionEntryIds = projection.postCompactionEntryIds
            entryIdsAfterErasure = projection.entryIdsAfterErasure
            var items: [(entry: ConversationEntry, message: ConversationJSON?)] = []
            for projected in projection.entries {
                if projected.messages.isEmpty { items.append((projected.entry, nil)) }
                for message in projected.messages {
                    items.append((projected.entry, message))
                }
            }
            self.items = items
            for (index, item) in items.enumerated() {
                guard let message = item.message, message.role == "user", message.isAttachmentHolder, let group = message.toolCallGroup else { continue }
                holders[group, default: []].append(index)
            }
        }

        func append(_ message: KWWKAI.Message, entryID: String?) {
            output.append(message)
            outputEntryIDs.append(entryID)
        }

        func append(contentsOf messages: [KWWKAI.Message], entryID: String?) {
            output.append(contentsOf: messages)
            outputEntryIDs.append(contentsOf: repeatElement(entryID, count: messages.count))
        }

        func invalidateUsageAnchor() {
            lastPostCompactionUsage = nil
            entryIDsAfterUsageAnchor.removeAll()
        }

        func recordPostCompactionUsageIfEligible(messageIndex: Int, entryID: String, message: ConversationJSON) {
            guard postCompactionEntryIds.contains(entryID), !entryIdsAfterErasure.contains(entryID) else { return }
            if let modelID = bridge.modelID, message.fd["modelId"]?.stringValue != modelID {
                return
            }
            guard let usageJSON = message["usage"],
                  let usage = try? ConversationJSONCoding.decode(PIUsage.self, from: usageJSON)
            else { return }
            let promptTokens = usage.input + usage.cacheRead + usage.cacheWrite
            guard promptTokens > 0 else { return }
            lastPostCompactionUsage = (messageIndex: messageIndex, usage: usage)
            entryIDsAfterUsageAnchor.removeAll()
        }

        func convert() async {
            for (index, item) in items.enumerated() {
                let entryID = item.entry.id
                if !item.entry.isErased, case let .contextEdit(targetId, _) = item.entry.body {
                    if lastPostCompactionUsage != nil, !entryIDsAfterUsageAnchor.contains(targetId) {
                        invalidateUsageAnchor()
                    }
                    continue
                }
                if lastPostCompactionUsage != nil {
                    entryIDsAfterUsageAnchor.insert(entryID)
                }
                guard let message = item.message else { continue }
                switch message.role {
                case "system":
                    system(message, entryID: entryID)
                case "compactionSummary":
                    compactionSummary(message)
                case "user":
                    await user(message, entryID: entryID)
                case "assistant":
                    await assistant(message, at: index, entryID: entryID)
                case "toolResult":
                    // Sent with its call.
                    continue
                default:
                    losses.append("\(Loss.message): a \(message.role ?? "message without a role") record")
                }
            }
            if lastPostCompactionUsage != nil, let currentTools = bridge.tools {
                let declared = TranscriptTools.currentTools(in: output)
                let expected = KWWKToolConversion.tools(from: currentTools)
                if !TranscriptTools.changes(from: declared, to: expected).isEmpty {
                    invalidateUsageAnchor()
                }
            }
        }

        // MARK: System & Compaction Summary

        func system(_ message: ConversationJSON, entryID: String) {
            let text = KWWKProjectionBridge.text(of: message)
            var changedSystemOrTools = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if output.contains(where: { $0.role != .system }) { laterPrompts.append(text) } else { leadingPrompts.append(text) }
            for (key, value) in message["sections"]?.objectValue ?? [:] {
                if let text = value.stringValue {
                    if sections[key] != text { changedSystemOrTools = true }
                    sections[key] = text
                } else if value.isNull {
                    if sections.removeValue(forKey: key) != nil { changedSystemOrTools = true }
                }
            }
            let added = (message["toolsAdded"]?.arrayValue ?? []).compactMap(KWWKToolConversion.tool(fromRecord:))
            let removed = (message["toolsRemoved"]?.arrayValue ?? []).compactMap { $0.stringValue ?? $0["name"]?.stringValue }
            if !added.isEmpty || !removed.isEmpty {
                changedSystemOrTools = true
            }
            if changedSystemOrTools {
                invalidateUsageAnchor()
            }
            guard !added.isEmpty || !removed.isEmpty else { return }
            append(.system(KWWKAI.SystemMessage(toolsAdded: added, toolsRemoved: removed, timestamp: message.timestamp)), entryID: entryID)
        }

        func compactionSummary(_ message: ConversationJSON) {
            guard let raw = message["summary"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty
            else { return }
            let wrapped = raw.hasPrefix("<previous-session-summary>")
                ? raw
                : "<previous-session-summary>\n\(raw)\n</previous-session-summary>"
            // Intentionally does NOT update `lastUserStart` so compaction summaries stay in `historyCount` and
            // remain excluded from `KWWKPromptCache.turnUserMessages`.
            append(.user(KWWKAI.UserMessage(text: wrapped, timestamp: message.timestamp, source: .compaction)), entryID: nil)
        }

        func systemPrompt() -> String {
            systemParts().map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.joined(separator: "\n\n")
        }

        /// The stored prompts before the first sent message, the sections in today's order, then the later stored prompts;
        /// the empty ones left out.
        func systemParts() -> [String] {
            let known = SystemSection.order.compactMap { sections[$0] }
            let others = sections.keys.filter { !SystemSection.order.contains($0) }.sorted().compactMap { sections[$0] }
            return (leadingPrompts + known + others + laterPrompts).filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        }

        // MARK: User

        func user(_ message: ConversationJSON, entryID: String) async {
            let isHolder = message.isAttachmentHolder
            if isHolder, let group = message.toolCallGroup, replayedGroups.contains(group) { return }
            if !isHolder { lastUserStart = output.count }
            for rendered in await renderedAttachments(of: message) {
                if case let .user(content, _) = rendered {
                    append(.user(KWWKAI.UserMessage(content: KWWKProjectionBridge.userBlocks(content), timestamp: message.timestamp)), entryID: entryID)
                }
            }
            let document = KWWKProjectionBridge.documentText(of: message)
            guard !document.isEmpty else { return }
            append(.user(KWWKAI.UserMessage(text: userText(message, document: document, isHolder: isHolder), timestamp: message.timestamp)), entryID: entryID)
        }

        func userText(_ message: ConversationJSON, document: String, isHolder: Bool) -> String {
            if let context = KWWKProjectionBridge.contextText(of: message) { return context + "\n\n" + document }
            let stamp = bridge.includeDynamicSystemInfo && bridge.placement == .finalUserMessage && !isHolder
                ? message.fd["promptTimestamp"]?.stringValue.flatMap(\.nilIfEmpty)
                : nil
            return ConversationSystemPromptBuilder.userMessageText(document, timestamp: stamp)
        }

        // MARK: Assistant

        func assistant(_ message: ConversationJSON, at index: Int, entryID: String) async {
            let calls = (message["content"]?.arrayValue ?? []).filter { $0["type"]?.stringValue == "toolCall" }
            let answers = self.results(answering: index)
            if !calls.isEmpty, let group = message.toolCallGroup {
                replayedGroups.insert(group)
                await groupReplay(message, at: index, entryID: entryID, calls: calls, results: answers, holders: holders[group] ?? [])
                return
            }
            if !calls.isEmpty {
                await legacyReplay(message, entryID: entryID, calls: calls, results: answers)
                return
            }
            let reasoning = KWWKProjectionBridge.thinking(of: message).nilIfEmpty
            if message.stopReason.isFailure {
                // `rewriteFailedTurns` gives it today's text; the document rules below are for replies that finished.
                var content: [KWWKAI.AssistantBlock] = reasoning.map { [KWWKProjectionBridge.thinkingBlock($0)] } ?? []
                let text = KWWKProjectionBridge.text(of: message)
                if !text.isEmpty { content.append(.text(KWWKAI.TextContent(text: text))) }
                if !content.isEmpty || message["errorMessage"]?.stringValue?.nilIfEmpty != nil {
                    let messageIndex = output.count
                    append(.assistant(stamped(content, from: message)), entryID: entryID)
                    recordPostCompactionUsageIfEligible(messageIndex: messageIndex, entryID: entryID, message: message)
                }
                append(contentsOf: await generatedImageCarriers(of: message), entryID: entryID)
                return
            }
            let document = KWWKProjectionBridge.assistantDocument(of: message)
            let carriers = await generatedImageCarriers(of: message)
            if message.fd["placeholder"] != nil, replaysStoredCall(after: index) {
                if let reasoning {
                    let messageIndex = output.count
                    append(.assistant(stamped([KWWKProjectionBridge.thinkingBlock(reasoning)], from: message)), entryID: entryID)
                    recordPostCompactionUsageIfEligible(messageIndex: messageIndex, entryID: entryID, message: message)
                }
                append(contentsOf: carriers, entryID: entryID)
                return
            }
            var content: [KWWKAI.AssistantBlock] = reasoning.map { [KWWKProjectionBridge.thinkingBlock($0)] } ?? []
            if !document.isEmpty { content.append(.text(KWWKAI.TextContent(text: document))) }
            if !content.isEmpty {
                let messageIndex = output.count
                append(.assistant(stamped(content, from: message)), entryID: entryID)
                recordPostCompactionUsageIfEligible(messageIndex: messageIndex, entryID: entryID, message: message)
            }
            append(contentsOf: carriers, entryID: entryID)
        }

        /// What the live turn sent: one assistant with every call, the results in call order, and the files the calls
        /// returned inside the results, followed by any transient generated-image carriers from the assistant reply.
        func groupReplay(
            _ message: ConversationJSON,
            at index: Int,
            entryID: String,
            calls: [ConversationJSON],
            results: [String: (index: Int, entryID: String, message: ConversationJSON)],
            holders: [Int],
        ) async {
            var toolCalls: [KWWKAI.ToolCall] = []
            var replies: [(id: String, index: Int, entryID: String, result: KWWKAI.ToolResultMessage)] = []
            for call in calls {
                guard let request = KWWKProjectionBridge.request(of: call) else { continue }
                toolCalls.append(toolCall(request, extraFields: call.fd["extraFields"]))
                if let result = results[request.id] {
                    replies.append((request.id, result.index, result.entryID, await toolResult(result.message, callId: request.id, toolName: request.name)))
                }
            }
            for holder in holders where holder > index {
                guard let holderMessage = items[holder].message else { continue }
                // The holder follows the result of the call that returned its files; an out-of-place one goes with the last.
                guard let target = replies.lastIndex(where: { $0.index < holder }) ?? replies.indices.last else {
                    losses.append("\(Loss.toolResultAttachment): the files of holder \(holderMessage["fd"]?["toolCallGroup"]?.stringValue ?? "?") have no result to go in")
                    continue
                }
                let files = await KWWKProjectionBridge.toolResultFiles(
                    KWWKProjectionBridge.editorAttachments(of: holderMessage, data: bridge.attachmentData, withTextFiles: false), capabilities: bridge.capabilities,
                )
                replies[target].result.content = KWWKProjectionBridge.addingFiles(files, to: replies[target].result.content)
            }
            let isPlaceholder = message.fd["placeholder"] != nil
            let document = KWWKProjectionBridge.assistantDocument(of: message)
            var content: [KWWKAI.AssistantBlock] = []
            if let reasoning = KWWKProjectionBridge.thinking(of: message).nilIfEmpty { content.append(KWWKProjectionBridge.thinkingBlock(reasoning)) }
            if !isPlaceholder, document.nilIfEmpty != nil { content.append(.text(KWWKAI.TextContent(text: document))) }
            content += toolCalls.map(KWWKAI.AssistantBlock.toolCall)
            let messageIndex = output.count
            append(.assistant(stamped(content, from: message)), entryID: entryID)
            recordPostCompactionUsageIfEligible(messageIndex: messageIndex, entryID: entryID, message: message)
            for reply in replies {
                append(.toolResult(reply.result), entryID: reply.entryID)
            }
            append(contentsOf: await generatedImageCarriers(of: message), entryID: entryID)
        }

        /// Calls stored without a group: each one alone, normalized against the current tools, then its result.
        func legacyReplay(
            _ message: ConversationJSON,
            entryID: String,
            calls: [ConversationJSON],
            results: [String: (index: Int, entryID: String, message: ConversationJSON)],
        ) async {
            for call in calls {
                guard let stored = KWWKProjectionBridge.request(of: call) else { continue }
                let request = await bridge.normalizeLegacyCall(stored)
                let messageIndex = output.count
                append(.assistant(stamped([.toolCall(toolCall(request, extraFields: nil))], from: message)), entryID: entryID)
                recordPostCompactionUsageIfEligible(messageIndex: messageIndex, entryID: entryID, message: message)
                if let result = results[stored.id] {
                    append(.toolResult(await toolResult(result.message, callId: request.id, toolName: request.name)), entryID: result.entryID)
                }
            }
            append(contentsOf: await generatedImageCarriers(of: message), entryID: entryID)
        }

        /// The tool results that answer the assistant at `index`: those after it and before the next assistant, as the
        /// projection pairs them (the first one for an id).
        func results(answering index: Int) -> [String: (index: Int, entryID: String, message: ConversationJSON)] {
            var results: [String: (index: Int, entryID: String, message: ConversationJSON)] = [:]
            for position in items.indices where position > index {
                guard let message = items[position].message else { continue }
                if message.role == "assistant" { break }
                if message.role == "toolResult", let id = message["toolCallId"]?.stringValue, results[id] == nil {
                    results[id] = (position, items[position].entry.id, message)
                }
            }
            return results
        }

        /// The next record replays a stored call (`replaysStoredToolCall` of the next row): an assistant with calls (the
        /// synthesized `<row>.call`), or a tool result whose call is in an earlier record.
        func replaysStoredCall(after index: Int) -> Bool {
            guard items.indices.contains(index + 1), let next = items[index + 1].message else { return false }
            switch next.role {
            case "assistant": return (next["content"]?.arrayValue ?? []).contains { $0["type"]?.stringValue == "toolCall" }
            case "toolResult": return !(next["toolCallId"]?.stringValue ?? "").isEmpty
            default: return false
            }
        }

        func stamped(_ content: [KWWKAI.AssistantBlock], from message: ConversationJSON) -> KWWKAI.AssistantMessage {
            let hasCalls = content.contains { if case .toolCall = $0 { true } else { false } }
            var stopReason = message.stopReason
            if stopReason == .stop, hasCalls { stopReason = .toolUse }
            return KWWKAI.AssistantMessage(
                content: content, api: bridge.target.api, provider: bridge.target.provider, model: bridge.target.id,
                stopReason: stopReason, errorMessage: message["errorMessage"]?.stringValue, timestamp: message.timestamp,
            )
        }

        // MARK: Tool Calls

        func toolCall(_ request: ToolRequest, extraFields: ConversationJSON?) -> KWWKAI.ToolCall {
            // `RequestSanitizer` trims the arguments and rebuilds empty ones from the request's tool schema.
            let arguments = ToolCallArgumentRepair.normalize(arguments: request.args, forToolNamed: request.name, using: bridge.tools)
            var call: KWWKAI.ToolCall
            if let parsed = try? ConversationJSON.parse(arguments), case .object = parsed {
                call = KWWKAI.ToolCall(id: request.id, name: request.name, arguments: KWWKToolConversion.jsonValue(parsed))
            } else {
                losses.append("\(Loss.toolCallArguments): call \(request.id) has arguments that are not a JSON object; sent as today on chat completions, as {} on the Responses API")
                call = KWWKAI.ToolCall(id: request.id, name: request.name, arguments: .object([:]), unparsedArguments: arguments)
            }
            guard let fields = extraFields?.objectValue, !fields.isEmpty else { return call }
            for key in fields.keys.sorted() {
                guard key == "extra_content", let content = fields[key], !content.isNull else {
                    losses.append("\(Loss.toolCallExtraField): call \(request.id) field \(key)")
                    continue
                }
                // kwwk sends a call's `thoughtSignature` back as `extra_content` when it holds Gemini's signature; any other
                // shape it would read differently (a top-level `thought_signature` becomes a message field), so it is not set.
                guard KWWKProjectionBridge.kwwkReplaysExtraContent(content) else {
                    losses.append("\(Loss.toolCallExtraField): call \(request.id) extra_content other than Gemini's thought_signature")
                    continue
                }
                call.thoughtSignature = content.canonicalString()
            }
            return call
        }

        func toolResult(_ message: ConversationJSON, callId: String, toolName: String) async -> KWWKAI.ToolResultMessage {
            var content: [KWWKAI.ToolResultBlock] = [.text(KWWKAI.TextContent(text: KWWKProjectionBridge.text(of: message)))]
            let attachments = KWWKProjectionBridge.editorAttachments(of: message, data: bridge.attachmentData, withTextFiles: false)
            if !attachments.isEmpty {
                let files = await KWWKProjectionBridge.toolResultFiles(attachments, capabilities: bridge.capabilities)
                content = KWWKProjectionBridge.addingFiles(files, to: content)
            }
            return KWWKAI.ToolResultMessage(
                toolCallId: callId, toolName: toolName, content: content,
                isError: message["isError"]?.boolValue ?? false, timestamp: message.timestamp,
            )
        }

        // MARK: Attachments

        func generatedImageCarriers(of message: ConversationJSON) async -> [KWWKAI.Message] {
            let attachments = KWWKProjectionBridge.editorAttachments(of: message, data: bridge.attachmentData)
            return await KWWKGeneratedImages.carrierMessages(attachments: attachments, capabilities: bridge.capabilities, timestamp: message.timestamp)
        }

        func renderedAttachments(of message: ConversationJSON) async -> [ChatRequestBody.Message] {
            let attachments = KWWKProjectionBridge.editorAttachments(of: message, data: bridge.attachmentData)
            guard !attachments.isEmpty else { return [] }
            return await ConversationAttachmentRenderer.messages(
                for: attachments,
                modelCapabilities: bridge.capabilities,
                hasScriptTool: bridge.hasScriptTool,
            )
        }
    }
}

// MARK: - Tool Result Files

extension KWWKProjectionBridge {
    /// The files a call returned, rendered for the model as today renders them (`ConversationAttachmentRenderer`) and split
    /// for kwwk: the images and audio, which kwwk sends in its carrier after the results (PM decision 1), and the text today
    /// sends with them (an audio clip's caption, a note that a file was skipped), which that carrier has no room for.
    /// Never a text file the model wrote for the user: the model sent its text in the call, and would pay for it again
    /// with every request.
    static func toolResultFiles(_ attachments: [RichEditorView.Object.Attachment], capabilities: Set<ModelCapabilities>) async -> (media: [KWWKAI.ToolResultBlock], notes: [String]) {
        let attachments = attachments.filter { $0.type != .text }
        guard !attachments.isEmpty else { return ([], []) }
        var media: [KWWKAI.ToolResultBlock] = []
        var notes: [String] = []
        for rendered in await ConversationAttachmentRenderer.messages(for: attachments, modelCapabilities: capabilities) {
            guard case let .user(content, _) = rendered else { continue }
            for block in userBlocks(content) {
                switch block {
                case let .image(image): media.append(.image(image))
                case let .audio(audio): media.append(.audio(audio))
                case let .text(text): notes.append(text.text)
                }
            }
        }
        return (media, notes)
    }

    /// A tool result's content with the files of `toolResultFiles` added: the notes on new lines after the result's text
    /// (kwwk sends a result's text blocks joined with a newline, so one block keeps the stored text what is sent), then the
    /// images and audio.
    static func addingFiles(_ files: (media: [KWWKAI.ToolResultBlock], notes: [String]), to content: [KWWKAI.ToolResultBlock]) -> [KWWKAI.ToolResultBlock] {
        var result = content
        if !files.notes.isEmpty {
            if let index = result.firstIndex(where: { if case .text = $0 { true } else { false } }), case let .text(text) = result[index] {
                result[index] = .text(KWWKAI.TextContent(text: toolResultText(text.text, notes: files.notes)))
            } else {
                result.insert(.text(KWWKAI.TextContent(text: toolResultText("", notes: files.notes))), at: 0)
            }
        }
        return result + files.media
    }

    /// A result's text with the notes of the files it returned, each on its own line.
    static func toolResultText(_ text: String, notes: [String]) -> String {
        ([text] + notes).filter { !$0.isEmpty }.joined(separator: "\n")
    }
}

// MARK: - Records

extension KWWKProjectionBridge {
    /// The stored request as `decodeToolRequestFromToolMessage` decodes it (`JSONDecoder`, no trimming).
    static func request(of call: ConversationJSON) -> ToolRequest? {
        guard let id = call["id"]?.stringValue, let name = call["name"]?.stringValue else { return nil }
        let args = call.fd["argumentsText"]?.stringValue ?? (call["arguments"] ?? .object([:])).canonicalString()
        let object: ConversationJSON = .object(["id": .string(id), "name": .string(name), "args": .string(args)])
        return try? JSONDecoder().decode(ToolRequest.self, from: object.canonicalData())
    }

    static func text(of message: ConversationJSON) -> String {
        switch message["content"] {
        case let .string(text): text
        case let .array(blocks):
            blocks.filter { $0["type"]?.stringValue == "text" && $0["fd"]?["kind"] == nil }.compactMap { $0["text"]?.stringValue }.joined()
        default: ""
        }
    }

    static func thinking(of message: ConversationJSON) -> String {
        (message["content"]?.arrayValue ?? []).filter { $0["type"]?.stringValue == "thinking" }.compactMap { $0["thinking"]?.stringValue }.joined()
    }

    static func hasAttachments(of message: ConversationJSON) -> Bool {
        (message["content"]?.arrayValue ?? []).contains { block in
            switch block["type"]?.stringValue {
            case "image":
                return (block["fd"] != nil && block["fd"] != .null) || !(block["data"]?.stringValue ?? "").isEmpty
            case "text":
                let kind = block["fd"]?["kind"]?.stringValue
                return kind == "audio" || kind == "document"
            default:
                return false
            }
        }
    }

    /// The row's document: the text blocks, or the placeholder text kept in `fd.placeholder`; a reply with only thinking
    /// (and no attachments) gets the in-memory "Empty message." of `refreshContentsFromDatabase`.
    static func assistantDocument(of message: ConversationJSON) -> String {
        if let placeholder = message.fd["placeholder"]?.stringValue { return placeholder }
        let text = text(of: message)
        if text.nilIfEmpty == nil, !thinking(of: message).isEmpty, !hasAttachments(of: message) { return String(localized: "Empty message.") }
        return text
    }

    /// The user's own text: text blocks without `fd.kind` (attachment and context blocks carry one).
    static func documentText(of message: ConversationJSON) -> String {
        switch message["content"] {
        case let .string(text): text
        case let .array(blocks):
            blocks.filter { $0["type"]?.stringValue == "text" && $0["fd"]?["kind"] == nil }.compactMap { $0["text"]?.stringValue }.joined()
        default: ""
        }
    }

    /// The context prefix the message was sent with, when it has one.
    static func contextText(of message: ConversationJSON) -> String? {
        let blocks = (message["content"]?.arrayValue ?? []).filter { $0["type"]?.stringValue == "text" && $0["fd"]?["kind"]?.stringValue == contextBlockKind }
        guard !blocks.isEmpty else { return nil }
        return blocks.compactMap { $0["text"]?.stringValue }.joined()
    }

    static func thinkingBlock(_ text: String) -> KWWKAI.AssistantBlock {
        .thinking(KWWKAI.ThinkingContent(thinking: text, thinkingSignature: reasoningSignature))
    }

    /// The attachment blocks of a record (images, and text blocks of kind audio or document) as editor attachments, the
    /// form today's rows hold them in. An image without `fd` that carries its bytes inline is taken as well. Without
    /// `withTextFiles` the text files are left out and not read: the model does not get back the ones it wrote
    /// (`toolResultFiles`).
    static func editorAttachments(of message: ConversationJSON, data: (String) -> Data?, withTextFiles: Bool = true) -> [RichEditorView.Object.Attachment] {
        (message["content"]?.arrayValue ?? []).compactMap { block -> RichEditorView.Object.Attachment? in
            guard let fd = block["fd"], !fd.isNull else {
                guard block["type"]?.stringValue == "image", let inline = block["data"]?.stringValue.flatMap({ Data(base64Encoded: $0) }), !inline.isEmpty else { return nil }
                return .init(id: UUID(), type: .image, name: "", previewImage: inline, imageRepresentation: inline, textRepresentation: "", storageSuffix: "")
            }
            let type: RichEditorView.Object.Attachment.AttachmentType
            switch (block["type"]?.stringValue, fd["kind"]?.stringValue) {
            case ("image", _): type = .image
            case ("text", "audio"): type = .audio
            case ("text", "document") where withTextFiles: type = .text
            default: return nil
            }
            let file = fd["file"]?.stringValue.flatMap(data) ?? Data()
            let preview = fd["preview"]?.stringValue.flatMap(data) ?? Data()
            let text = type == .text ? String(decoding: file, as: UTF8.self) : (fd["description"]?.stringValue ?? "")
            return .init(
                id: fd["id"]?.stringValue.flatMap(UUID.init(uuidString:)) ?? UUID(), type: type, name: fd["name"]?.stringValue ?? "",
                previewImage: preview, imageRepresentation: type == .text ? Data() : file, textRepresentation: text,
                storageSuffix: fd["storageSuffix"]?.stringValue ?? "",
                isTruncated: fd["truncated"]?.boolValue ?? false,
                totalLines: fd["totalLines"]?.int64Value.map(Int.init),
                totalCharacters: fd["totalCharacters"]?.int64Value.map(Int.init),
                originalByteCount: fd["bytes"]?.int64Value,
                conversationFile: fd["conversationFile"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 },
            )
        }
    }

    /// Today's rendered user content as kwwk blocks. kwwk writes `data:<type>;base64,<data>` for an image and the
    /// format of `audio/<format>` for audio, the same parts as today's.
    static func userBlocks(_ content: ChatRequestBody.Message.MessageContent<String, [ChatRequestBody.Message.ContentPart]>) -> [KWWKAI.UserBlock] {
        switch content {
        case let .text(text):
            return [.text(KWWKAI.TextContent(text: text))]
        case let .parts(parts):
            return parts.compactMap { part -> KWWKAI.UserBlock? in
                switch part {
                case let .text(text): return .text(KWWKAI.TextContent(text: text))
                case let .imageURL(url, _): return imageContent(dataURL: url).map(KWWKAI.UserBlock.image)
                case let .audioBase64(data, format): return .audio(KWWKAI.AudioContent(data: data, mimeType: "audio/\(format)"))
                }
            }
        }
    }

    static func imageContent(dataURL url: URL) -> KWWKAI.ImageContent? {
        let string = url.absoluteString
        let marker = ";base64,"
        guard string.hasPrefix("data:"), let range = string.range(of: marker) else {
            logger.errorFile("[KWWK] an attachment image is not a data URL")
            return nil
        }
        let mimeType = String(string[string.index(string.startIndex, offsetBy: 5) ..< range.lowerBound])
        return KWWKAI.ImageContent(data: String(string[range.upperBound...]), mimeType: mimeType)
    }

    /// Whether kwwk sends `extra_content` back as it was received: it rebuilds only `{"google"|"vertex": {"thought_signature": …}}`
    /// from the signature (`OpenAICompletionsProvider+Request.swift` `parseStoredToolCallSignature`).
    static func kwwkReplaysExtraContent(_ content: ConversationJSON) -> Bool {
        guard let object = content.objectValue else { return false }
        for namespace in ["google", "vertex"] {
            if let signature = object[namespace]?["thought_signature"]?.stringValue, !signature.isEmpty {
                return content == .object([namespace: .object(["thought_signature": .string(signature)])])
            }
        }
        return false
    }
}

// MARK: - Record Fields

private extension ConversationJSON {
    var role: String? { self["role"]?.stringValue }
    var fd: ConversationJSON { self["fd"] ?? .null }
    var isAttachmentHolder: Bool { fd["attachmentHolder"]?.boolValue == true }
    var toolCallGroup: String? { fd["toolCallGroup"]?.stringValue }
    var timestamp: Int64 { self["timestamp"]?.int64Value ?? 0 }

    /// pi's stop reasons; one kwwk does not have (`pending`, `deferred`) reads as `stop`.
    var stopReason: KWWKAI.StopReason {
        switch self["stopReason"]?.stringValue {
        case "length": .length
        case "toolUse": .toolUse
        case "error": .error
        case "aborted": .aborted
        default: .stop
        }
    }
}

private extension KWWKAI.StopReason {
    var isFailure: Bool { self == .error || self == .aborted }
}
