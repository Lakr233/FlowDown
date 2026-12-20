@testable import ChatClientKit
@preconcurrency @testable import FlowDown
import Foundation
import MCP
import Storage
import Testing

@Suite(.serialized, .globalAppState)
struct ConversationPromptTests {
    private typealias Builder = ConversationSystemPromptBuilder

    enum API: String, CaseIterable {
        case completions
        case responses
    }

    @Test
    func `tool guidance, web search absence, dynamic info toggles, and memory omission`() async throws {
        let noRuntime = Builder.Dependencies(runtimeSystemInfoProvider: nil)
        let withTools = await buildMessages("continue", tools: true, deps: noRuntime)
        let withoutTools = await buildMessages("continue", tools: false, deps: noRuntime)
        let guidance = try #require(withTools.compactMap(\.systemText).last)
        #expect(guidance == Builder.toolGuidance && withoutTools.compactMap(\.systemText).isEmpty)
        #expect(withTools.last?.plainUserText == "continue" && withoutTools.last?.plainUserText == "continue")

        let search = await buildMessages("search this", tools: false, deps: noRuntime)
        #expect(promptTexts(in: search).allSatisfy { !$0.contains("Web Search Mode:") })

        let enabled = await buildMessages("hello", tools: false, timestamp: ConvTest.sampleTimestamp)
        let disabled = await buildMessages("hello", tools: false, timestamp: ConvTest.sampleTimestamp, deps: .init(runtimeSystemInfoProvider: nil, messageTimestampProvider: nil))
        #expect(enabled.compactMap(\.systemText) == ["runtime info for test-model"] && enabled.last?.userTextSplit.context?.contains(ConvTest.sampleTimestamp) == true)
        #expect(disabled.compactMap(\.systemText).isEmpty && disabled.last?.userTextSplit.context == nil && disabled.last?.userStringContent == "hello")

        for tools in [true, false] {
            let texts = promptTexts(in: await buildMessages("continue", tools: tools, timestamp: ConvTest.sampleTimestamp))
            #expect(texts.allSatisfy { !$0.localizedCaseInsensitiveContains("memor") && !$0.contains("Recent conversation context") })
        }
        #expect(!Builder.toolGuidance.localizedCaseInsensitiveContains("memor"))
    }

    @Test
    func `system vs user placement, Apple Intelligence instructions, minute timestamps, and live dependencies`() async throws {
        var userPlaced: [ChatRequestBody.Message] = [
            .system(content: .text("stored prompt")), .user(content: .text("earlier question")), .assistant(content: .text("earlier answer")),
        ]
        await append(to: &userPlaced, "final user message", tools: true, timestamp: ConvTest.sampleTimestamp)
        #expect(userPlaced.count == 6 && userPlaced.compactMap(\.systemText).count == 3)
        #expect(userPlaced[0].systemText == "stored prompt" && userPlaced[1].systemText == "runtime info for test-model" && userPlaced[2].systemText == Builder.toolGuidance && userPlaced[3].plainUserText == "earlier question")
        let finalText = try #require(userPlaced.last?.userStringContent)
        #expect(finalText.hasSuffix(Builder.contextSectionClosing + "\n\nfinal user message") && userPlaced.last?.plainUserText == "final user message")
        let context = try #require(userPlaced.last?.userTextSplit.context)
        #expect(context == Builder.contextSectionOpening + "\nCurrent Time: \(ConvTest.sampleTimestamp)\n" + Builder.contextSectionClosing && !context.contains("runtime info for test-model"))

        var systemPlaced: [ChatRequestBody.Message] = [.system(content: .text("stored prompt"))]
        await append(to: &systemPlaced, "final user message", tools: true, timestamp: ConvTest.sampleTimestamp, placement: .systemMessages)
        #expect(systemPlaced.compactMap(\.systemText) == ["stored prompt", "runtime info for test-model", Builder.toolGuidance, "Current Time: \(ConvTest.sampleTimestamp)"])
        #expect(systemPlaced.last?.userStringContent == "final user message")
        let instructions = AppleIntelligencePromptBuilder.makeInstructions(persona: "", messages: systemPlaced, additionalDirectives: [])
        #expect(instructions.contains("runtime info for test-model") && instructions.contains(ConvTest.sampleTimestamp) && !instructions.localizedCaseInsensitiveContains("memor"))
        #expect(AppleIntelligencePromptBuilder.makePrompt(from: systemPlaced) == "final user message")

        #expect(Builder.contextPlacement(for: "cloud-model") == .finalUserMessage && Builder.contextPlacement(for: PrivateCloudComputeCenter.modelIdentifier) == .systemMessages)
        if #available(iOS 26.0, macCatalyst 26.0, *) { #expect(Builder.contextPlacement(for: AppleIntelligenceModel.shared.modelIdentifier) == .systemMessages) }

        let tz = try #require(TimeZone(identifier: "Asia/Shanghai"))
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = tz
        let m0 = try #require(cal.date(from: DateComponents(year: 2026, month: 12, day: 9, hour: 22, minute: 52, second: 3)))
        let m1 = try #require(cal.date(from: DateComponents(year: 2026, month: 12, day: 9, hour: 22, minute: 52, second: 58)))
        let m2 = try #require(cal.date(from: DateComponents(year: 2026, month: 12, day: 9, hour: 22, minute: 53, second: 0)))
        #expect(m0.promptDateTime(in: tz) == "2026-12-09 22:52 Wednesday (Asia/Shanghai, GMT+08:00)" && m1.promptDateTime(in: tz) == m0.promptDateTime(in: tz))
        #expect(m2.promptDateTime(in: tz) == "2026-12-09 22:53 Wednesday (Asia/Shanghai, GMT+08:00)")
        let staticInfo = Builder.runtimeSystemInfo(modelName: "test-model", localeIdentifier: "en_US")
        #expect(staticInfo.contains("test-model") && staticInfo.contains("en_US") && !staticInfo.contains("2026-12-09"))

        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        let manager = ModelManager.shared
        let original = manager.includeDynamicSystemInfo
        defer { manager.includeDynamicSystemInfo = original }
        manager.includeDynamicSystemInfo = false
        let disabled = Builder.Dependencies.live()
        #expect(disabled.runtimeSystemInfoProvider == nil && disabled.messageTimestampProvider == nil)
        manager.includeDynamicSystemInfo = true
        let enabled = Builder.Dependencies.live()
        let runtimeProvider = try #require(enabled.runtimeSystemInfoProvider)
        let timestampProvider = try #require(enabled.messageTimestampProvider)
        let liveInfo = runtimeProvider("test-model")
        #expect(liveInfo.contains("test-model") && liveInfo.contains(Locale.current.identifier) && timestampProvider(ConvTest.sampleTimestamp).contains(ConvTest.sampleTimestamp))
    }

    @Test @MainActor
    func `session replay preserves frozen timestamps leaves legacy messages untouched and matches bytes across turns`() async throws {
        try await ConvTest.withSession { _, session in
            ConvTest.append(session, .system, "System prompt")
            ConvTest.append(session, .user, "Legacy question")
            ConvTest.append(session, .assistant, "Legacy answer")
            let stampedUser = ConvTest.append(session, .user, "New question")
            session.recordPromptTimestamp(ConvTest.sampleTimestamp, on: stampedUser)
            let holder = ConvTest.append(session, .user, "Received an image")
            session.markAsAttachmentHolder(holder)
            session.recordPromptTimestamp(ConvTest.sampleTimestamp, on: holder)
            ConvTest.append(session, .assistant, "New answer")

            #expect(await ConvTest.replay(session, placement: .finalUserMessage, dynamicInfo: true).compactMap(\.userStringContent) == [
                "Legacy question", Builder.userMessageText("New question", timestamp: ConvTest.sampleTimestamp), "Received an image",
            ])
            #expect(await ConvTest.replay(session, placement: .finalUserMessage, dynamicInfo: false).compactMap(\.userStringContent) == ["Legacy question", "New question", "Received an image"])
            #expect(await ConvTest.replay(session, placement: .systemMessages, dynamicInfo: true).compactMap(\.userStringContent) == ["Legacy question", "New question", "Received an image"])

            session.update(messageIdentifier: stampedUser.objectId, content: "Edited question")
            try await ConvTest.waitUntil { stampedUser.document == "Edited question" }
            #expect(session.promptTimestamp(of: stampedUser) == ConvTest.sampleTimestamp)
        }

        try await ConvTest.withSession { _, session in
            ConvTest.append(session, .system, Self.storedPrompt)
            let deps = Builder.Dependencies(runtimeSystemInfoProvider: { Builder.runtimeSystemInfo(modelName: $0, localeIdentifier: "en_US") }, messageTimestampProvider: { Builder.messageTimestampContext($0) })
            @MainActor
            func runTurn(_ userText: String, _ timestamp: String) async -> [ChatRequestBody.Message] {
                var messages = await ConvTest.replay(session, placement: .finalUserMessage, dynamicInfo: true)
                session.recordPromptTimestamp(timestamp, on: ConvTest.append(session, .user, userText))
                await append(to: &messages, userText, tools: true, timestamp: timestamp, deps: deps)
                return messages
            }
            let turn1 = await runTurn("What should I pack?", ConvTest.sampleTimestamp)
            ConvTest.append(session, .assistant, "Pack a raincoat.")
            let turn2 = await runTurn("What about shoes?", Self.turnTwoTime)
            #expect(turn2.count == turn1.count + 2)
            for api in API.allCases {
                let turn1Prefix = try encode(api, ChatRequestBody(messages: turn1))
                let turn2Prefix = try encode(api, ChatRequestBody(messages: Array(turn2.prefix(turn1.count))))
                #expect(turn2Prefix == turn1Prefix)
            }
        }
    }

    @Test(arguments: API.allCases)
    func `prompt cache prefix stays byte-identical across tool order, timestamp, user edits, and multi-round turns`(_ api: API) async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        let first = try await serializedBody(api, userText: "What should I pack?", timestamp: ConvTest.sampleTimestamp)
        let reordered = try await serializedBody(api, userText: "What should I pack?", timestamp: ConvTest.sampleTimestamp, mcpTools: Array(Self.mcpTools.reversed()))
        #expect(first == reordered)

        let later = try await serializedBody(api, userText: "What should I pack?", timestamp: Self.turnTwoTime)
        #expect(first != later)
        let contextStart = try #require(first.range(of: Data(((api == .completions ? "{\"content\":\"" : "{\"content\":[{\"text\":\"") + Builder.contextSectionOpening).utf8))).lowerBound
        let contextEnd = try #require(first.range(of: Data(Builder.contextSectionClosing.utf8), options: .backwards)).upperBound
        #expect(commonPrefixLength(first, later) > contextStart && commonSuffixLength(first, later) >= first.count - contextEnd)

        let differentUser = try await serializedBody(api, userText: "Is it going to rain?", timestamp: ConvTest.sampleTimestamp)
        #expect(first != differentUser)
        let userRange = try #require(first.range(of: Data("What should I pack?".utf8)))
        #expect(commonPrefixLength(first, differentUser) >= userRange.lowerBound && commonSuffixLength(first, differentUser) >= first.count - userRange.upperBound)

        var turn1Round2Messages = Self.history
        await append(to: &turn1Round2Messages, "What should I pack?", tools: true, timestamp: ConvTest.sampleTimestamp, deps: cacheDependencies())
        let turn1ToolCall: ChatRequestBody.Message = .assistant(content: nil, toolCalls: [.init(id: "call_weather", function: .init(name: "web_scraper", arguments: #"{"url":"https://example.com/weather"}"#))])
        let turn1ToolResult: ChatRequestBody.Message = .tool(content: .text("Rainy, 12C"), toolCallID: "call_weather")
        turn1Round2Messages += [turn1ToolCall, turn1ToolResult]
        let turn1Round2 = try encode(api, ChatRequestBody(messages: turn1Round2Messages, tools: toolDefinitions(mcpTools: Self.mcpTools)))
        let turn1ReplayedUser = ChatRequestBody.Message.user(content: .text(Builder.userMessageText("What should I pack?", timestamp: ConvTest.sampleTimestamp, timestampFormatter: { "Current Time: \($0)" })))
        let turn2 = try await serializedBody(api, history: Self.history + [turn1ReplayedUser, turn1ToolCall, turn1ToolResult, .assistant(content: .text("Pack a raincoat."))], userText: "What about shoes?", timestamp: Self.turnTwoTime)

        let turn1UserEnd = try #require(first.range(of: Data("What should I pack?".utf8))).upperBound
        #expect(commonPrefixLength(first, turn1Round2) >= turn1UserEnd && commonPrefixLength(first, turn2) >= turn1UserEnd)
        let turn1ToolEnd = try #require(turn1Round2.range(of: Data("Rainy, 12C".utf8))).upperBound
        #expect(commonPrefixLength(turn1Round2, turn2) >= turn1ToolEnd)
        if api == .responses {
            let instructions1 = try #require(ConvTest.jsonObject(first)["instructions"] as? String)
            let instructions2 = try #require(ConvTest.jsonObject(turn2)["instructions"] as? String)
            #expect(instructions1 == instructions2)
        }

        let shuffledTools = try encode(api, ChatRequestBody(messages: [.user(content: .text("hello"))], tools: toolDefinitions(mcpTools: [Self.mcpTools[3], Self.mcpTools[0], Self.mcpTools[2], Self.mcpTools[1]])))
        let orderedTools = try encode(api, ChatRequestBody(messages: [.user(content: .text("hello"))], tools: toolDefinitions(mcpTools: Self.mcpTools)))
        #expect(shuffledTools == orderedTools)
        let tools = try #require(ConvTest.jsonObject(orderedTools)["tools"] as? [[String: Any]])
        let names = tools.compactMap { (($0["function"] as? [String: Any])?["name"] as? String) ?? ($0["name"] as? String) }
        let builtInTools: [any ModelTool] = [MTWebScraperTool(), MTQueryCalendarTool()]
        #expect(names == builtInTools.compactMap { $0.definition.functionName } + ["fetch_page", "search", "add_event", "list_events"])
    }

    @Test
    func `serialized wire format and MCP tool sorting`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        let completions = try ConvTest.jsonObject(await serializedBody(.completions, userText: "What should I pack?", timestamp: ConvTest.sampleTimestamp))
        let messages = try #require(completions["messages"] as? [[String: Any]])
        let systemMessages = messages.filter { $0["role"] as? String == "system" }
        #expect(systemMessages.count == 1 && messages.first?["role"] as? String == "system")
        let system = try #require(systemMessages.first?["content"] as? String)
        #expect(system.hasPrefix(Self.storedPrompt) && system.contains("test-model") && system.contains("en_US") && system.contains(Builder.toolGuidance) && !system.contains(ConvTest.sampleTimestamp))

        let userMessages = messages.filter { $0["role"] as? String == "user" }
        #expect(userMessages.count == 2 && userMessages.allSatisfy { $0["content"] is String })
        let finalText = try #require(messages.last?["content"] as? String)
        #expect(finalText.hasPrefix(Builder.contextSectionOpening + "\n") && finalText.contains(ConvTest.sampleTimestamp) && !finalText.contains("test-model") && finalText.hasSuffix(Builder.contextSectionClosing + "\n\nWhat should I pack?"))

        let responses = try ConvTest.jsonObject(await serializedBody(.responses, userText: "What should I pack?", timestamp: ConvTest.sampleTimestamp))
        let instructions = try #require(responses["instructions"] as? String)
        #expect(instructions == system)
        let input = try #require(responses["input"] as? [[String: Any]])
        let finalContent = try #require(input.last?["content"] as? [[String: Any]])
        #expect(finalContent.count == 1 && finalContent.first?["text"] as? String == finalText)

        let expected = Self.mcpTools.map { "\($0.serverName)/\($0.name)" }
        for permutation in [Self.mcpTools, Array(Self.mcpTools.reversed()), [Self.mcpTools[2], Self.mcpTools[0], Self.mcpTools[3], Self.mcpTools[1]]] {
            #expect(MCPService.sortedForListing(permutation).map { "\($0.serverName)/\($0.name)" } == expected)
        }
    }

    private static let turnTwoTime = "2026-12-10 08:15 Thursday (Asia/Shanghai, GMT+08:00)"
    private static let storedPrompt = "You are a helpful assistant. Chat was created at 2026-11-11 09:41 Wednesday GMT+08:00."
    private static var history: [ChatRequestBody.Message] {
        [
            .system(content: .text(storedPrompt)), .user(content: .text("Plan a weekend in Kyoto.")),
            .assistant(content: nil, toolCalls: [.init(id: "call_1", function: .init(name: "web_scraper", arguments: #"{"url":"https://example.com/kyoto"}"#))]),
            .tool(content: .text("Kyoto travel guide"), toolCallID: "call_1"), .assistant(content: .text("Here is a plan.")),
        ]
    }
    private static var mcpTools: [MCPToolInfo] {
        [
            mcpTool("fetch_page", "alpha.example.com", ["url", "max_length", "format"]),
            mcpTool("search", "alpha.example.com", ["query", "limit"]),
            mcpTool("add_event", "zeta.example.com", ["title", "start", "end", "all_day"]),
            mcpTool("list_events", "zeta.example.com", ["from", "to"]),
        ]
    }
    private static func mcpTool(_ name: String, _ server: String, _ props: [String]) -> MCPToolInfo {
        let schemaProps = Dictionary(uniqueKeysWithValues: props.map { ($0, Value.object(["type": .string("string"), "description": .string($0)])) })
        return MCPToolInfo(name: name, description: "\(name) on \(server)", inputSchema: .object(["type": .string("object"), "properties": .object(schemaProps), "required": .array(props.map { .string($0) })]), serverID: "server-\(server)", serverName: server)
    }

    private func stubDependencies() -> Builder.Dependencies { .init(runtimeSystemInfoProvider: { "runtime info for \($0)" }, messageTimestampProvider: { "Current Time: \($0)" }) }
    private func cacheDependencies() -> Builder.Dependencies { .init(runtimeSystemInfoProvider: { Builder.runtimeSystemInfo(modelName: $0, localeIdentifier: "en_US") }, messageTimestampProvider: { "Current Time: \($0)" }) }

    private func append(to messages: inout [ChatRequestBody.Message], _ userText: String, tools: Bool, timestamp: String? = nil, placement: Builder.ContextPlacement = .finalUserMessage, deps: Builder.Dependencies? = nil) async {
        await Builder.appendMessages(to: &messages, input: .init(userText: userText, modelName: "test-model", modelWillExecuteTools: tools, userMessageTimestamp: timestamp, contextPlacement: placement), dependencies: deps ?? stubDependencies())
    }

    private func buildMessages(_ userText: String, tools: Bool, timestamp: String? = nil, deps: Builder.Dependencies? = nil) async -> [ChatRequestBody.Message] {
        var messages: [ChatRequestBody.Message] = []
        await append(to: &messages, userText, tools: tools, timestamp: timestamp, deps: deps)
        return messages
    }

    private func promptTexts(in messages: [ChatRequestBody.Message]) -> [String] { messages.compactMap(\.systemText) + [messages.last?.userTextSplit.context].compactMap { $0 } }

    private func toolDefinitions(mcpTools: [MCPToolInfo]) -> [ChatRequestBody.Tool] {
        let mcp = MCPService.sortedForListing(mcpTools).map { MCPTool(toolInfo: $0, mcpService: MCPService.shared) as any ModelTool }
        let builtIns: [any ModelTool] = [MTWebScraperTool(), MTQueryCalendarTool()]
        return ModelToolSet(tools: builtIns + mcp).definitions ?? []
    }

    private func serializedBody(_ api: API, history: [ChatRequestBody.Message] = Self.history, userText: String, timestamp: String, mcpTools: [MCPToolInfo] = Self.mcpTools) async throws -> Data {
        var messages = history
        await append(to: &messages, userText, tools: true, timestamp: timestamp, deps: cacheDependencies())
        return try encode(api, ChatRequestBody(messages: messages, tools: toolDefinitions(mcpTools: mcpTools)))
    }

    private func encode(_ api: API, _ body: ChatRequestBody) throws -> Data {
        let request: URLRequest
        switch api {
        case .completions:
            let c = RemoteCompletionsChatClient(model: "test-model", baseURL: "https://example.com", path: "/v1/chat/completions", apiKey: "test-key")
            request = try c.makeURLRequest(body: c.resolve(body: body, stream: true))
        case .responses:
            let c = RemoteResponsesChatClient(model: "test-model", baseURL: "https://example.com", path: "/v1/responses", apiKey: "test-key")
            request = try c.makeURLRequest(body: c.resolve(body: body, stream: true))
        }
        return try #require(request.httpBody)
    }

    private func commonPrefixLength(_ lhs: Data, _ rhs: Data) -> Int { zip(lhs, rhs).prefix { $0 == $1 }.count }
    private func commonSuffixLength(_ lhs: Data, _ rhs: Data) -> Int { zip(lhs.reversed(), rhs.reversed()).prefix { $0 == $1 }.count }
}

private extension ChatRequestBody.Tool {
    var functionName: String? {
        switch self {
        case let .function(name, _, _, _): name
        }
    }
}

private extension ChatRequestBody.Message {
    var systemText: String? {
        if case let .system(.text(text), _) = self { return text }
        return nil
    }
    var plainUserText: String? { userTextSplit.text }
    var userStringContent: String? {
        if case let .user(.text(text), _) = self { return text }
        return nil
    }
    var userTextSplit: (context: String?, text: String?) {
        guard let text = userStringContent else { return (nil, nil) }
        let opening = ConversationSystemPromptBuilder.contextSectionOpening
        let closing = ConversationSystemPromptBuilder.contextSectionClosing + "\n\n"
        guard text.hasPrefix(opening), let end = text.range(of: closing) else { return (nil, text) }
        return (String(text[..<end.lowerBound]) + ConversationSystemPromptBuilder.contextSectionClosing, String(text[end.upperBound...]))
    }
}
