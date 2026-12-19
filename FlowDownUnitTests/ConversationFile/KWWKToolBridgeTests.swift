@testable import ChatClientKit
import Combine
@preconcurrency @testable import FlowDown
import Foundation
import KWWKAgent
import KWWKAI
@testable import Storage
import Testing

/// FlowDown's tools on kwwk (`KWWKToolBridge`): a kwwk agent with the bridge's tools and hooks runs against a scripted
/// model (`KWWKScriptedHTTPClient`, nothing leaves the process), and what the model reads back is held against what
/// today's session sends for the same calls (`PromptCacheHarness` runs `doInfere` on the same scripted replies).
@Suite(.serialized, .globalAppState)
struct KWWKToolBridgeTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    typealias Tools = PromptCacheTools

    // MARK: Fixtures

    struct Call {
        let id: String
        let name: String
        let args: String
        init(_ id: String, _ name: String, _ args: String = "{}") {
            self.id = id
            self.name = name
            self.args = args
        }
    }

    /// The unit tests' audio fixture.
    static let clip: Data = (try? Data(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/sample.m4a"))) ?? Data()

    /// Returns a line of text and an audio clip, which comes back with a caption ("[name]" and its duration and size).
    static let recorder = Tools.StubTool("recorder") { _ in .init(text: "Recorded.", audio: [.init(name: "memo", data: clip, mimeType: "audio/mp4")]) }

    /// Returns the arguments it got, as the JSON text a tool reads.
    static let echo = Tools.StubTool("echo") { .init(text: $0.json) }

    /// A tool defined as an MCP tool is (`MCPTool.definition`, `strict: true`).
    final class StrictTool: ModelTool, @unchecked Sendable {
        var definition: ChatRequestBody.Tool { KWWKBridgeTests.mcpTool }
        var interfaceName: String { "mcp_lookup" }
        var interfaceIcon: String { "server.rack" }
        func execute(_: ModelToolArguments, context _: ModelToolContext) async throws -> ModelToolOutput { .init(text: "Found.") }
    }

    final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String] = []
        func add(_ entry: String) { lock.withLock { entries.append(entry) } }
        var all: [String] { lock.withLock { entries } }
    }

    /// Logs when each call starts and ends, and takes a while in between.
    static func step(_ log: Log) -> Tools.StubTool {
        Tools.StubTool("step") { arguments in
            let name = arguments.string("query") ?? "?"
            log.add("start \(name)")
            try await Task.sleep(for: .milliseconds(40))
            log.add("end \(name)")
            return .init(text: "Step \(name) done.")
        }
    }

    /// `private_notes` (private data, so it asks first) that logs each run.
    static func privateNotes(_ log: Log) -> Tools.StubTool {
        Tools.StubTool("private_notes", access: .privateData) { _ in
            log.add("private_notes ran")
            return .init(text: "Secret notes.")
        }
    }

    static func configuration(_ capabilities: Set<ModelCapabilities>) -> KWWKModelFactory.Configuration {
        KWWKModelFactory.Configuration(
            identifier: "gpt-4.1", endpoint: KWWKParity.endpoint, token: KWWKParity.token, capabilities: capabilities.union([.tool]), contextWindow: 100_000,
        )
    }

    static func bridge(_ tools: [any ModelTool], capabilities: Set<ModelCapabilities> = [], gate: ModelToolApprovalGate = ModelToolApprovalGate()) -> KWWKToolBridge {
        KWWKToolBridge(toolSet: ModelToolSet(tools: tools), context: .headless, capabilities: capabilities.union([.tool]), gate: gate)
    }

    // MARK: Running The Agent

    final class Events: @unchecked Sendable {
        private let lock = NSLock()
        private var log: [String] = []
        private var last: AgentRunSummary?

        func add(_ event: AgentEvent) {
            lock.withLock {
                switch event {
                case let .toolExecutionStart(id, _, _): log.append("start \(id)")
                case let .toolExecutionEnd(id, _, _, isError): log.append("end \(id)\(isError ? " error" : "")")
                case let .agentEnd(_, summary): last = summary
                default: break
                }
            }
        }

        var all: [String] { lock.withLock { log } }
        var summary: AgentRunSummary? { lock.withLock { last } }
    }

    struct Run {
        let bodies: [Data]
        let messages: [KWWKAI.Message]
        let summary: AgentRunSummary?
        let events: [String]
        let error: Swift.Error?

        var toolResults: [KWWKAI.ToolResultMessage] {
            messages.compactMap { message -> KWWKAI.ToolResultMessage? in
                guard case let .toolResult(result) = message else { return nil }
                return result
            }
        }

        func result(_ id: String) -> KWWKAI.ToolResultMessage? { toolResults.last { $0.toolCallId == id } }
    }

    /// One prompt through a kwwk agent made as the app makes it (`KWWKModelFactory`), with the bridge installed.
    @MainActor
    static func run(_ bridge: KWWKToolBridge, client: KWWKScriptedHTTPClient, started: (Agent) -> Void = { _ in }) async throws -> Run {
        let model = Self.configuration(bridge.capabilities)
        let registry = try await KWWKModelFactory.registry(model, tools: bridge.definitions, client: client)
        var options = KWWKModelFactory.agentOptions(model, registry: registry, systemPrompt: "You are FlowDown.", messages: [], tools: [])
        bridge.install(into: &options)
        let agent = Agent(options: options)
        started(agent)
        let events = Events()
        let unsubscribe = agent.subscribe { event, _ in events.add(event) }
        defer { unsubscribe() }
        var failure: Swift.Error?
        do { try await agent.prompt("Go.") } catch { failure = error }
        return Run(bodies: client.bodies, messages: agent.state.messages, summary: events.summary, events: events.all, error: failure)
    }

    // MARK: Request Bodies

    static func messages(_ body: Data) -> [[String: Any]] { KWWKBridgeTests.messages(body) }

    /// kwwk's tool results in a request: the text of each, by call id.
    static func toolTexts(_ body: Data) -> [String: String] {
        var texts: [String: String] = [:]
        for message in messages(body) where message["role"] as? String == "tool" {
            guard let id = message["tool_call_id"] as? String else { continue }
            texts[id] = message["content"] as? String ?? KWWKWireComparison.canonical(message["content"])
        }
        return texts
    }

    static func toolResultOrder(_ body: Data) -> [String] {
        messages(body).filter { $0["role"] as? String == "tool" }.compactMap { $0["tool_call_id"] as? String }
    }

    static func callArguments(_ body: Data) -> [String: String] {
        var arguments: [String: String] = [:]
        for message in messages(body) {
            for call in message["tool_calls"] as? [[String: Any]] ?? [] {
                guard let id = call["id"] as? String else { continue }
                arguments[id] = (call["function"] as? [String: Any])?["arguments"] as? String
            }
        }
        return arguments
    }

    /// The images and audio of kwwk's carrier after the results: `image_url` or `input_audio`, with the audio's format.
    static func carriedMedia(_ body: Data) -> [String] {
        var media: [String] = []
        for message in messages(body) where message["role"] as? String == "user" {
            guard let parts = message["content"] as? [[String: Any]], let label = parts.first?["text"] as? String, KWWKWireComparison.carrierLabels.contains(label) else { continue }
            for part in parts.dropFirst() {
                let type = part["type"] as? String ?? "?"
                media.append(type == "input_audio" ? "input_audio \((part["input_audio"] as? [String: Any])?["format"] as? String ?? "?")" : type)
            }
        }
        return media
    }

    /// Today's tool results in a request body, by call id.
    static func todayToolTexts(_ body: ChatRequestBody) -> [String: String] {
        var results: [String: String] = [:]
        for case let .tool(content, id) in body.messages {
            switch content {
            case let .text(text): results[id] = text
            case let .parts(parts): results[id] = parts.joined(separator: "\n")
            }
        }
        return results
    }

    static func todayCallArguments(_ body: ChatRequestBody) -> [String: String] {
        var arguments: [String: String] = [:]
        for case let .assistant(_, toolCalls, _) in body.messages {
            for call in toolCalls ?? [] {
                arguments[call.id] = call.function.arguments
            }
        }
        return arguments
    }

    /// What today sends after the results of a round for the files the calls returned: the text of each message (a
    /// caption, a skipped-file note) and its images and audio.
    static func todayFiles(_ body: ChatRequestBody) -> (notes: [String], media: [String]) {
        guard let lastResult = body.messages.lastIndex(where: { if case .tool = $0 { true } else { false } }) else { return ([], []) }
        var notes: [String] = []
        var media: [String] = []
        for case let .user(content, _) in body.messages[(lastResult + 1)...] {
            switch content {
            case let .text(text): notes.append(text)
            case let .parts(parts):
                for part in parts {
                    switch part {
                    case let .text(text): notes.append(text)
                    case .imageURL: media.append("image_url")
                    case let .audioBase64(_, format): media.append("input_audio \(format)")
                    }
                }
            }
        }
        return (notes, media)
    }

    /// Both texts are the same JSON value.
    static func sameJSON(_ a: String?, _ b: String?) -> Bool {
        guard let a, let b else { return a == b }
        if a == b { return true }
        let parse = { (text: String) in try? JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed]) }
        guard let left = parse(a), let right = parse(b) else { return false }
        return KWWKWireComparison.canonical(left) == KWWKWireComparison.canonical(right)
    }

    // MARK: Definitions

    /// One kwwk tool per FlowDown tool, named by its function name, with today's definition (the `reason` parameter
    /// included); the first request's tools and messages are today's, the allow-list apart, for the built-in tools and
    /// with a tool defined as an MCP tool is (which makes every tool strict, as today).
    @Test @MainActor
    func `definitions: one kwwk tool per FlowDown tool, and the request's tools are today's`() async throws {
        let builtIn = ModelToolsManager.shared.tools.map { $0 as any ModelTool }
        #expect(builtIn.count >= 10)
        for modelTools in [builtIn, builtIn + [StrictTool()]] {
            let strict = modelTools.count > builtIn.count
            let bridge = Self.bridge(modelTools)
            let definitions = try #require(bridge.definitions)
            #expect(bridge.tools.map(\.name) == modelTools.map { $0.functionName })
            #expect(bridge.tools.map(\.label) == modelTools.map { $0.interfaceName })
            #expect(bridge.tools.map(\.name) == definitions.map(\.functionName))
            for tool in bridge.tools {
                guard case let .object(schema) = tool.parameters, case let .array(required)? = schema["required"], case let .object(properties)? = schema["properties"] else {
                    Issue.record("\(tool.name) has no object schema")
                    continue
                }
                #expect(required.contains(.string(ModelToolReason.key)) && properties[ModelToolReason.key] != nil, "\(tool.name) carries today's reason parameter")
            }

            var options = KWWKModelFactory.agentOptions(Self.configuration([]), registry: APIRegistry(), systemPrompt: "", messages: [], tools: [])
            bridge.install(into: &options)
            #expect(options.toolExecution == .sequential && options.maxTurns == 64 && options.beforeToolCall != nil && options.afterToolCall != nil)
            #expect(options.initialState.tools.map(\.name) == bridge.tools.map(\.name))

            let run = try await Self.run(bridge, client: KWWKScriptedHTTPClient([KWWKScriptedHTTPClient.text("Hello.")]))
            let sent = try #require(run.bodies.first)
            let today = try TodayWire.request(
                TodayWire.body([.system(content: .text("You are FlowDown.")), .user(content: .text("Go."))], capabilities: [.tool], tools: definitions), Self.configuration([]),
            )
            let comparison = KWWKWireComparison.compare(today: today.body, kwwk: sent, deepSeek: false)
            #expect(comparison.differences.isEmpty, "strict \(strict): \(comparison.differences)")
            let kwwkTools = KWWKWireComparison.canonical(KWWKBridgeTests.object(sent)["tools"])
            let todayTools = KWWKWireComparison.canonical(KWWKBridgeTests.object(today.body)["tools"])
            #expect(kwwkTools == todayTools, "kwwk \(kwwkTools)\ntoday \(todayTools)")
            #expect(KWWKBridgeTests.strictFlags(sent) == Array(repeating: Optional(strict), count: modelTools.count))
            #expect(run.bodies.count == 1, "\(run.bodies.count) requests")
            #expect(run.summary?.reachedMaxTurns == false)
        }
    }

    // MARK: Execute

    /// `execute`: `reason` taken out, the tool run with the session's context, its text as one text block, its images
    /// and audio as today renders them for the model after it, a throw as today's failure text.
    @Test @MainActor
    func `execute: today's text, images and audio after it, today's failure text, reason taken out`() async throws {
        func execute(_ bridge: KWWKToolBridge, _ name: String, _ args: [String: JSONValue], id: String) async throws -> (content: [KWWKAI.ToolResultBlock], outcome: KWWKToolBridge.Outcome) {
            let tool = try #require(bridge.tools.first { $0.name == name })
            let result = try await tool.execute(id, .object(args), nil, nil)
            return (result.content, try #require(bridge.outcome(for: id)))
        }
        func text(_ value: String) -> KWWKAI.ToolResultBlock { .text(KWWKAI.TextContent(text: value)) }

        let plain = Self.bridge([Tools.lookup, Tools.ping, Tools.broken, Self.echo])
        let lookup = try await execute(plain, "lookup", ["query": .string("Kyoto"), "reason": .string("Check the weather")], id: "call_lookup")
        #expect(lookup.content == [text("Result for Kyoto.")])
        #expect(lookup.outcome.kind == .succeeded && !lookup.outcome.isError && lookup.outcome.state == ToolCallState.succeeded)
        #expect(lookup.outcome.message == "Result for Kyoto." && lookup.outcome.interfaceName == "lookup" && lookup.outcome.attachments.isEmpty)

        let ping = try await execute(plain, "ping", ["reason": .string("Ping")], id: "call_ping")
        #expect(ping.content == [text("Tool executed successfully with no output")])

        let echo = try await execute(plain, "echo", ["query": .string("x"), "reason": .string("Why")], id: "call_echo")
        #expect(echo.content == [text(#"{"query":"x"}"#)], "reason is not passed to the tool")

        let broken = try await execute(plain, "broken", ["reason": .string("Try")], id: "call_broken")
        #expect(broken.content == [text("Tool execution failed. Reason: Disk is full.")])
        #expect(broken.outcome.kind == .failed && broken.outcome.isError && broken.outcome.state == ToolCallState.failed && broken.outcome.message == "Disk is full.")

        // An image: sent to a vision model as today renders it, and kept for the holder row either way.
        for capabilities in [Set<ModelCapabilities>([.visual]), []] {
            let bridge = Self.bridge([Tools.snapshot], capabilities: capabilities)
            let snapshot = try await execute(bridge, "snapshot", ["reason": .string("Look")], id: "call_snapshot")
            #expect(snapshot.outcome.attachments.count == 1 && snapshot.outcome.attachments.first?.type == .image)
            #expect(snapshot.outcome.message == ConversationSession.collectedAttachmentsSummary(1, tool: "snapshot"))
            #expect(snapshot.content.first == text("Collected 1 attachments from tool snapshot."))
            if capabilities.contains(.visual) {
                let stored = try #require(snapshot.outcome.attachments.first).imageRepresentation
                let payload = try #require(ImageAttachmentProcessor.sendablePayload(for: stored))
                #expect(snapshot.content.count == 2 && snapshot.content.last == .image(KWWKAI.ImageContent(data: payload.data.base64EncodedString(), mimeType: payload.mimeType)))
            } else {
                #expect(snapshot.content.count == 1, "a model without vision gets no image, as today")
            }
        }

        // Audio: the clip, and today's caption on a line of the text.
        for capabilities in [Set<ModelCapabilities>([.auditory]), []] {
            let bridge = Self.bridge([Self.recorder], capabilities: capabilities)
            let recorded = try await execute(bridge, "recorder", ["reason": .string("Record")], id: "call_recorder")
            let attachment = try #require(recorded.outcome.attachments.first)
            #expect(recorded.outcome.attachments.count == 1 && attachment.type == .audio && !attachment.textRepresentation.isEmpty)
            let caption = "[\(attachment.name)]\n\(attachment.textRepresentation)"
            #expect(recorded.content.first == text("Recorded.\nCollected 1 attachments from tool recorder.\n" + caption))
            #expect(recorded.outcome.modelText == "Recorded.\nCollected 1 attachments from tool recorder." && recorded.outcome.notes == [caption])
            // A later request rebuilds the same result from the kept text and the files, as `groupReplay` does.
            let replayed = await KWWKProjectionBridge.addingFiles(
                KWWKProjectionBridge.toolResultFiles(recorded.outcome.attachments, capabilities: bridge.capabilities), to: [text(recorded.outcome.modelText)],
            )
            #expect(replayed == recorded.content)
            let rendered = await ConversationAttachmentRenderer.messages(for: [attachment], modelCapabilities: capabilities)
            if capabilities.contains(.auditory) {
                guard case let .user(.parts(parts), _)? = rendered.first, case let .audioBase64(data, format)? = parts.first else {
                    Issue.record("today renders no audio: \(rendered)")
                    continue
                }
                #expect(recorded.content.count == 2 && recorded.content.last == .audio(KWWKAI.AudioContent(data: data, mimeType: "audio/\(format)")))
            } else {
                #expect(recorded.content.count == 1)
            }
        }
    }

    // MARK: Parity With Today

    /// Every kind of call in one round, through today's session and through kwwk with the bridge: the model reads the same
    /// text for each call (a file's caption on a line after it, PM decision 1), the call's arguments go back as today,
    /// the approval card asks the same, and the same images and audio are sent.
    @Test @MainActor
    func `one round of every kind of call: the model reads today's text for each, and the arguments go back as today`() async throws {
        let calls = [
            Call("call_kyoto", "lookup", #"{"query":"Kyoto","reason":"Check the weather"}"#),
            Call("call_osaka", "LOOKUP", #"{ "query" : "Osaka" }"#),
            Call("call_ping", "ping"),
            Call("call_snapshot", "snapshot", #"{"reason":"Look"}"#),
            Call("call_private", "private_notes", #"{"reason":"Read my notes"}"#),
            Call("call_broken", "broken", #"{"reason":"Try"}"#),
            Call("call_missing", "missing_tool", #"{"query":"x"}"#),
            Call("call_raw", "lookup", #""Kyoto""#),
            Call("call_cut", "lookup", #"{"query": "Ky"#),
            Call("call_recorder", "recorder", #"{"reason":"Record"}"#),
        ]
        let tools: [any ModelTool] = [Tools.lookup, Tools.ping, Tools.snapshot, Tools.privateNotes, Tools.broken, Self.recorder]
        for capabilities in [Set<ModelCapabilities>([.visual, .auditory]), []] {
            try await Harness.run(capabilities: capabilities, tools: tools, requiresConfirmation: true) { h in
                var todayCards: [ModelToolApprovalRequest] = []
                let watching = h.session.toolApprovalGate.pendingRequest.compactMap { $0 }.sink { todayCards.append($0) }
                defer { watching.cancel() }
                let round: [ChatResponseChunk] = calls.map { ChatResponseChunk.tool(ToolRequest(id: $0.id, name: $0.name, args: $0.args)) }
                let requests = try await h.send("Go.", replies: [round, [ChatResponseChunk.text("Done.")]])
                let today = try #require(requests.count == 2 ? requests[1].body : nil)

                let gate = ModelToolApprovalGate()
                var kwwkCards: [ModelToolApprovalRequest] = []
                let denying = gate.pendingRequest.compactMap { $0 }.sink { request in
                    kwwkCards.append(request)
                    gate.resolve(request.id, with: .deny)
                }
                defer { denying.cancel() }
                let bridge = Self.bridge(tools, capabilities: capabilities, gate: gate)
                let run = try await Self.run(bridge, client: KWWKScriptedHTTPClient([KWWKScriptedHTTPClient.calls(calls), KWWKScriptedHTTPClient.text("Done.")]))
                let sent = try #require(run.bodies.count == 2 ? run.bodies[1] : nil)

                let todayTexts = Self.todayToolTexts(today)
                let kwwkTexts = Self.toolTexts(sent)
                let files = Self.todayFiles(today)
                #expect(Self.toolResultOrder(sent) == calls.map(\.id))
                for call in calls {
                    let expected = try #require(todayTexts[call.id], "today sent no result for \(call.id)")
                    let withFiles = call.id == "call_recorder" ? ([expected] + files.notes).joined(separator: "\n") : expected
                    #expect(kwwkTexts[call.id] == withFiles, "\(capabilities) \(call.id): kwwk \(kwwkTexts[call.id] ?? "nil"), today \(withFiles)")
                }
                #expect(files.notes.count == 1, "\(capabilities): today sends the clip's caption: \(files.notes)")
                #expect(kwwkTexts["call_missing"] == "No tool named missing_tool is available. Call one of the provided tools instead.")
                #expect(kwwkTexts["call_private"] == "The user denied this call. Do not retry it unless the user asks you to.")
                #expect(kwwkTexts["call_broken"] == "Tool execution failed. Reason: Disk is full.")
                #expect(kwwkTexts["call_osaka"] == "Result for Osaka.")

                // The arguments go back as today: the same JSON, and text that is not a JSON object as the model sent it.
                let todayArguments = Self.todayCallArguments(today)
                let kwwkArguments = Self.callArguments(sent)
                for call in calls {
                    #expect(Self.sameJSON(kwwkArguments[call.id], todayArguments[call.id]), "\(call.id): kwwk \(kwwkArguments[call.id] ?? "nil"), today \(todayArguments[call.id] ?? "nil")")
                }
                #expect(kwwkArguments["call_raw"] == #""Kyoto""# && kwwkArguments["call_cut"] == #"{"query": "Ky"#)

                // The same images and audio, in kwwk's one carrier after the results.
                #expect(Self.carriedMedia(sent) == files.media, "\(capabilities)")
                #expect(files.media == (capabilities.isEmpty ? [] : ["image_url", "input_audio wav"]))

                // The same card, and the same error flags and rows.
                func fields(_ card: ModelToolApprovalRequest) -> [String] {
                    [card.toolName, card.icon, card.source ?? "-", card.reason ?? "-", card.summary ?? "-", card.arguments, card.argumentOrder.joined(separator: ","), card.code ?? "-"]
                }
                #expect(todayCards.count == 1 && kwwkCards.map(fields) == todayCards.map(fields), "kwwk \(kwwkCards.map(fields)), today \(todayCards.map(fields))")
                let failed: Set<String> = ["call_private", "call_broken", "call_missing"]
                for call in calls {
                    #expect(run.result(call.id)?.isError == failed.contains(call.id), "\(call.id)")
                    let outcome = try #require(bridge.outcome(for: call.id))
                    let row = try #require(h.session.messages.first { h.session.decodeToolRequestFromToolMessage($0)?.id == call.id })
                    #expect(outcome.state == row.toolStatus.state && outcome.message == row.toolStatus.message, "\(call.id): kwwk \(outcome.message), today \(row.toolStatus.message)")
                }
                #expect(bridge.outcome(for: "call_missing")?.kind == .unknownTool && bridge.outcome(for: "call_private")?.kind == .denied)
            }
        }
    }

    /// Ato 5324: a file a tool returns with a caption. The caption text the new path sends is the text today sends.
    @Test @MainActor
    func `a tool's audio clip: the caption the model reads is today's, for a model that hears and one that does not`() async throws {
        for capabilities in [Set<ModelCapabilities>([.auditory]), []] {
            try await Harness.run(capabilities: capabilities, tools: [Self.recorder]) { h in
                let requests = try await h.send("Record a memo.", replies: [[.tool(ToolRequest(id: "call_memo", name: "recorder", args: #"{"reason":"Record"}"#))], [.text("Done.")]])
                let today = try #require(requests.count == 2 ? requests[1].body : nil)
                let files = Self.todayFiles(today)
                let caption = try #require(files.notes.first)
                #expect(files.notes.count == 1 && caption.hasPrefix("[memo.m4a]\n"), "\(files.notes)")

                let bridge = Self.bridge([Self.recorder], capabilities: capabilities)
                let run = try await Self.run(bridge, client: KWWKScriptedHTTPClient([KWWKScriptedHTTPClient.calls([Call("call_memo", "recorder", #"{"reason":"Record"}"#)]), KWWKScriptedHTTPClient.text("Done.")]))
                let sent = try #require(run.bodies.count == 2 ? run.bodies[1] : nil)
                let text = try #require(Self.toolTexts(sent)["call_memo"])
                let todayText = try #require(Self.todayToolTexts(today)["call_memo"])
                #expect(text == todayText + "\n" + caption, "kwwk \(text.debugDescription), today \(todayText.debugDescription) then \(caption.debugDescription)")
                #expect(text.components(separatedBy: "\n").suffix(caption.components(separatedBy: "\n").count).joined(separator: "\n") == caption)
                #expect(Self.carriedMedia(sent) == files.media && files.media == (capabilities.isEmpty ? [] : ["input_audio wav"]))
            }
        }
    }

    // MARK: Approval

    /// Today's rule: a tool that needs approval asks through the session's gate; allowed it runs, denied the model reads
    /// today's text, and a run stopped while the card is open is today's cancelled call. Calls kwwk runs and calls it
    /// answers on its own (no `reason`) ask alike.
    @Test @MainActor
    func `approval: allowed runs, denied and stopped give today's texts, and no card when confirmation is off`() async throws {
        let original = ModelToolAuthorization.requiresConfirmation
        defer { ModelToolAuthorization.requiresConfirmation = original }
        ModelToolAuthorization.requiresConfirmation = true
        let calls = [Call("call_with_reason", "private_notes", #"{"reason":"Read my notes"}"#), Call("call_no_reason", "private_notes")]

        for decision in [ModelToolApprovalDecision.approve, .deny] {
            let log = Log()
            let gate = ModelToolApprovalGate()
            var cards: [ModelToolApprovalRequest] = []
            let answering = gate.pendingRequest.compactMap { $0 }.sink { request in
                cards.append(request)
                gate.resolve(request.id, with: decision)
            }
            defer { answering.cancel() }
            let bridge = Self.bridge([Self.privateNotes(log)], gate: gate)
            let run = try await Self.run(bridge, client: KWWKScriptedHTTPClient([KWWKScriptedHTTPClient.calls(calls), KWWKScriptedHTTPClient.text("Done.")]))
            let sent = try #require(run.bodies.count == 2 ? run.bodies[1] : nil)
            #expect(cards.map(\.toolName) == ["private_notes", "private_notes"] && cards.map(\.reason) == ["Read my notes", nil])
            for call in calls {
                let outcome = try #require(bridge.outcome(for: call.id))
                if decision == .approve {
                    #expect(Self.toolTexts(sent)[call.id] == "Secret notes." && outcome.kind == .succeeded && run.result(call.id)?.isError == false)
                } else {
                    #expect(Self.toolTexts(sent)[call.id] == "The user denied this call. Do not retry it unless the user asks you to.")
                    #expect(outcome.kind == .denied && outcome.message == ConversationSession.deniedToolCallMessage && outcome.state == ToolCallState.failed)
                    #expect(run.result(call.id)?.isError == true)
                }
            }
            #expect(log.all.count == (decision == .approve ? 2 : 0))
        }

        // Stopped while the card is open: today's cancelled call; a later call of the round never runs (today it gets no
        // row, and a later request sends "." for it).
        do {
            let log = Log()
            let gate = ModelToolApprovalGate()
            final class Holder: @unchecked Sendable { var agent: Agent? }
            let holder = Holder()
            let stopping = gate.pendingRequest.compactMap { $0 }.sink { _ in holder.agent?.abort() }
            defer { stopping.cancel() }
            let bridge = Self.bridge([Self.privateNotes(log), Tools.lookup], gate: gate)
            let round = [Call("call_private", "private_notes", #"{"reason":"Read my notes"}"#), Call("call_after", "lookup", #"{"query":"Kyoto","reason":"Then this"}"#)]
            let run = try await Self.run(bridge, client: KWWKScriptedHTTPClient([KWWKScriptedHTTPClient.calls(round), KWWKScriptedHTTPClient.text("Done.")])) { holder.agent = $0 }
            let stopped = try #require(bridge.outcome(for: "call_private"))
            #expect(stopped.kind == .cancelled && stopped.modelText == "Cancelled by user." && stopped.message == ConversationSession.cancelledToolCallMessage)
            #expect(log.all.isEmpty && run.bodies.count == 1)
            if let after = bridge.outcome(for: "call_after") {
                #expect(after.kind == .notRun && after.modelText == ".")
            }
            #expect(bridge.outcome(for: "call_after")?.kind != .succeeded)
        }

        // Confirmation off: no card.
        ModelToolAuthorization.requiresConfirmation = false
        let log = Log()
        let gate = ModelToolApprovalGate()
        var cards = 0
        let counting = gate.pendingRequest.compactMap { $0 }.sink { request in
            cards += 1
            gate.resolve(request.id, with: .deny)
        }
        defer { counting.cancel() }
        let bridge = Self.bridge([Self.privateNotes(log)], gate: gate)
        let run = try await Self.run(bridge, client: KWWKScriptedHTTPClient([KWWKScriptedHTTPClient.calls(calls), KWWKScriptedHTTPClient.text("Done.")]))
        #expect(cards == 0 && log.all.count == 2 && run.bodies.count == 2)
    }

    // MARK: Unknown Tools

    /// kwwk answers a name no tool has with "Tool … not found"; the model reads today's text instead, and a name that
    /// differs only in case runs the tool, as today.
    @Test @MainActor
    func `unknown tool: the model reads today's text, not kwwk's, and a name in another case runs the tool`() async throws {
        let bridge = Self.bridge([Tools.lookup])
        let calls = [Call("call_missing", "web_search", #"{"query":"tea","reason":"Search"}"#), Call("call_case", "Lookup", #"{"query":"Nara","reason":"Check"}"#)]
        let run = try await Self.run(bridge, client: KWWKScriptedHTTPClient([KWWKScriptedHTTPClient.calls(calls), KWWKScriptedHTTPClient.text("Done.")]))
        let sent = try #require(run.bodies.count == 2 ? run.bodies[1] : nil)
        let texts = Self.toolTexts(sent)
        #expect(texts["call_missing"] == "No tool named web_search is available. Call one of the provided tools instead.")
        #expect(texts["call_missing"]?.contains("not found") == false)
        #expect(texts["call_case"] == "Result for Nara.")
        let missing = try #require(bridge.outcome(for: "call_missing"))
        #expect(missing.kind == .unknownTool && missing.interfaceName == nil && missing.message == ConversationSession.unknownToolMessage("web_search") && missing.state == ToolCallState.failed)
        #expect(run.result("call_missing")?.isError == true && run.result("call_case")?.isError == false)
        #expect(bridge.tool(named: "LOOKUP")?.functionName == "lookup" && bridge.tool(named: "web_search") == nil)
    }

    // MARK: One Call At A Time

    /// Several calls in one reply run one after another in the order the model wrote them, whether kwwk runs them or
    /// answers them on its own (no `reason`); the results go back in that order.
    @Test @MainActor
    func `parallel calls run one at a time in call order`() async throws {
        let log = Log()
        let bridge = Self.bridge([Self.step(log)])
        let calls = [
            Call("call_a", "step", #"{"query":"a","reason":"First"}"#), Call("call_b", "step", #"{"query":"b"}"#), Call("call_c", "step", #"{"query":"c","reason":"Third"}"#),
        ]
        let run = try await Self.run(bridge, client: KWWKScriptedHTTPClient([KWWKScriptedHTTPClient.calls(calls), KWWKScriptedHTTPClient.text("Done.")]))
        #expect(log.all == ["start a", "end a", "start b", "end b", "start c", "end c"])
        #expect(run.events == ["start call_a", "end call_a", "start call_b", "end call_b", "start call_c", "end call_c"])
        let sent = try #require(run.bodies.count == 2 ? run.bodies[1] : nil)
        #expect(Self.toolResultOrder(sent) == ["call_a", "call_b", "call_c"])
        #expect(Self.toolTexts(sent) == ["call_a": "Step a done.", "call_b": "Step b done.", "call_c": "Step c done."])
    }

    // MARK: Round Limit

    /// Today stops after 64 rounds of calls without a 65th request and shows its hint; kwwk with the bridge stops at the
    /// same point, and says so in a way the session can turn into today's hint.
    @Test @MainActor
    func `the round limit: 64 requests with calls, then today's hint instead of kwwk's error reply`() async throws {
        let limit = ConversationSession.toolRoundLimit
        #expect(limit == 64 && KWWKToolBridge.maxTurns == limit)
        #expect(KWWKToolBridge.roundLimitHint == ConversationSession.roundLimitHint(limit))

        let call = { (index: Int) in Call("call_\(index)", "lookup", #"{"query":"Kyoto","reason":"Again"}"#) }
        let bridge = Self.bridge([Tools.lookup])
        let run = try await Self.run(bridge, client: KWWKScriptedHTTPClient { index in KWWKScriptedHTTPClient.calls([call(index)]) })
        #expect(run.bodies.count == limit, "kwwk sent \(run.bodies.count) requests")
        #expect(run.toolResults.count == limit && run.toolResults.allSatisfy { $0.isError == false })
        let summary = try #require(run.summary)
        #expect(KWWKToolBridge.reachedRoundLimit(summary))
        let last = try #require(run.messages.last)
        #expect(KWWKToolBridge.isRoundLimitReply(last))
        #expect(run.messages.dropLast().allSatisfy { !KWWKToolBridge.isRoundLimitReply($0) })
        // The last request is like the first: the same tools and system prompt, no "final turn" instruction.
        let first = KWWKBridgeTests.object(run.bodies[0])
        let final = KWWKBridgeTests.object(run.bodies[limit - 1])
        #expect(KWWKWireComparison.canonical(first["tools"]) == KWWKWireComparison.canonical(final["tools"]))
        #expect(KWWKWireComparison.canonical(Self.messages(run.bodies[0]).first) == KWWKWireComparison.canonical(Self.messages(run.bodies[limit - 1]).first))

        // A run that ends on its own is not at the limit.
        let short = try await Self.run(Self.bridge([Tools.lookup]), client: KWWKScriptedHTTPClient([call(0), call(1), call(2)].map { KWWKScriptedHTTPClient.calls([$0]) } + [KWWKScriptedHTTPClient.text("Done.")]))
        #expect(short.bodies.count == 4 && short.summary.map(KWWKToolBridge.reachedRoundLimit) == false)
        #expect(short.messages.last.map(KWWKToolBridge.isRoundLimitReply) == false)

        // Today: the same number of requests, then the hint.
        try await Harness.run(tools: [Tools.lookup]) { h in
            let replies: [[ChatResponseChunk]] = (0 ..< limit).map { index in [ChatResponseChunk.tool(ToolRequest(id: call(index).id, name: "lookup", args: call(index).args))] }
            let requests = try await h.send("Go.", replies: replies)
            #expect(requests.count == run.bodies.count)
            #expect(h.hints == [KWWKToolBridge.roundLimitHint])
        }
    }

    // MARK: Arguments That Are Not An Object

    /// Today sends a call's arguments as the model wrote them (trimmed) when they are not a JSON object; kwwk keeps that
    /// text aside and would send `{}`, so the chat completions body gets the text back by call id.
    @Test
    func `arguments that are not a JSON object go back as the model's text`() {
        let model = KWWKModelFactory.model(Self.configuration([]))
        let calls = [
            KWWKAI.ToolCall(id: "call_raw", name: "lookup", arguments: .object([:]), unparsedArguments: "  \"Kyoto\"\n"),
            KWWKAI.ToolCall(id: "call_ok", name: "lookup", arguments: .object(["query": .string("Nara")])),
        ]
        let context = KWWKAI.Context(systemPrompt: "", messages: [
            .assistant(KWWKAI.AssistantMessage(content: calls.map { .toolCall($0) }, api: model.api, provider: model.provider, model: model.id, stopReason: .toolUse, timestamp: 1)),
        ])
        let toolCalls: [[String: Any]] = [
            ["id": "call_raw", "type": "function", "function": ["name": "lookup", "arguments": "{}"] as [String: Any]],
            ["id": "call_ok", "type": "function", "function": ["name": "lookup", "arguments": #"{"query":"Nara"}"#] as [String: Any]],
        ]
        let assistant: [String: Any] = ["role": "assistant", "tool_calls": toolCalls]
        var root: [String: Any] = ["messages": [assistant]]
        KWWKRequestRewrite.restoringUnparsedArguments(in: &root, context: context)
        let restored = ((root["messages"] as? [[String: Any]])?.first?["tool_calls"] as? [[String: Any]] ?? []).map { ($0["function"] as? [String: Any])?["arguments"] as? String }
        #expect(restored == [#""Kyoto""#, #"{"query":"Nara"}"#])
    }
}

private typealias Harness = PromptCacheHarness

/// kwwk's HTTP seam with a scripted model: request `n` gets reply `n` (an SSE chat-completions stream), and every body
/// is kept.
final class KWWKScriptedHTTPClient: HTTPClient, @unchecked Sendable {
    private let lock = NSLock()
    private let reply: @Sendable (Int) -> Data
    private var log: [Data] = []

    init(reply: @escaping @Sendable (Int) -> Data) { self.reply = reply }

    /// The replies in order, then a plain "Done." for any request after them.
    convenience init(_ replies: [Data]) {
        let fallback = Self.text("Done.")
        self.init { index in index < replies.count ? replies[index] : fallback }
    }

    var bodies: [Data] { lock.withLock { log } }

    func stream(url: URL, method _: String, headers _: [String: String], body: Data?, cancellation _: CancellationHandle?) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, Swift.Error>) {
        let index = lock.withLock {
            log.append(body ?? Data())
            return log.count - 1
        }
        let data = reply(index)
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "text/event-stream"])!
        let stream = AsyncThrowingStream<Data, Swift.Error> { continuation in
            continuation.yield(data)
            continuation.finish()
        }
        return (response, stream)
    }

    static func chunk(_ delta: [String: Any], finish: String? = nil) -> String {
        let choice: [String: Any] = ["index": 0, "delta": delta, "finish_reason": finish.map { $0 as Any } ?? NSNull()]
        let object: [String: Any] = ["id": "scripted", "object": "chat.completion.chunk", "created": 0, "model": "scripted", "choices": [choice]]
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
        return "data: " + String(decoding: data, as: UTF8.self) + "\n\n"
    }

    /// A reply with these calls, their arguments as the model wrote them.
    static func calls(_ calls: [KWWKToolBridgeTests.Call]) -> Data {
        var text = chunk(["role": "assistant"])
        for (index, call) in calls.enumerated() {
            let function: [String: Any] = ["name": call.name, "arguments": call.args]
            let toolCall: [String: Any] = ["index": index, "id": call.id, "type": "function", "function": function]
            text += chunk(["tool_calls": [toolCall]])
        }
        text += chunk([:], finish: "tool_calls") + "data: [DONE]\n\n"
        return Data(text.utf8)
    }

    static func text(_ reply: String) -> Data {
        Data((chunk(["role": "assistant", "content": reply]) + chunk([:], finish: "stop") + "data: [DONE]\n\n").utf8)
    }
}
