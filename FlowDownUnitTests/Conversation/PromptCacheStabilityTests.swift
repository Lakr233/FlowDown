//
//  PromptCacheStabilityTests.swift
//  FlowDownUnitTests
//
//  Providers reuse a cached prompt only for an identical prefix. These tests
//  serialize real request bodies, through the same `resolve` and
//  `makeURLRequest` steps the clients' `streamingChat` takes, and check that
//  the entire prefix — system prompt, fixed runtime info, tool guidance,
//  earlier timestamped user messages, tool calls, and assistant replies —
//  stays byte-for-byte identical across turns and multi-round tool loops.
//

@testable import ChatClientKit
@preconcurrency @testable import FlowDown
import Foundation
import MCP
import Storage
import Testing

@Suite(.serialized)
struct PromptCacheStabilityTests {
    enum API: String, CaseIterable {
        case completions
        case responses
    }

    init() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
    }

    @Test(arguments: API.allCases)
    func `same input serializes to identical bytes`(_ api: API) async throws {
        let first = try await serializedBody(api, userText: "What should I pack?", timestamp: Self.turnOneTime)
        let second = try await serializedBody(
            api,
            userText: "What should I pack?",
            timestamp: Self.turnOneTime,
            mcpTools: Array(Self.mcpTools.reversed()),
        )
        #expect(first == second)
    }

    @Test(arguments: API.allCases)
    func `changing only the timestamp keeps everything outside the final user context identical`(_ api: API) async throws {
        let earlier = try await serializedBody(api, userText: "What should I pack?", timestamp: Self.turnOneTime)
        let later = try await serializedBody(api, userText: "What should I pack?", timestamp: Self.turnTwoTime)
        #expect(earlier != later)

        let contextStart = try #require(earlier.range(of: Data(Self.finalMessageOpening(api).utf8))).lowerBound
        let contextEnd = try #require(
            earlier.range(of: Data(ConversationSystemPromptBuilder.contextSectionClosing.utf8), options: .backwards),
        ).upperBound
        // Every byte before the final user message matches, and so does
        // everything after its context block (Responses sorts `instructions`
        // and `tools` after `input`).
        #expect(commonPrefixLength(earlier, later) > contextStart)
        #expect(commonSuffixLength(earlier, later) >= earlier.count - contextEnd)
    }

    @Test(arguments: API.allCases)
    func `changing only the user message keeps everything before it identical`(_ api: API) async throws {
        let first = try await serializedBody(api, userText: "What should I pack?", timestamp: Self.turnOneTime)
        let second = try await serializedBody(api, userText: "Is it going to rain?", timestamp: Self.turnOneTime)
        #expect(first != second)

        let userText = try #require(first.range(of: Data("What should I pack?".utf8)))
        #expect(commonPrefixLength(first, second) >= userText.lowerBound)
        #expect(commonSuffixLength(first, second) >= first.count - userText.upperBound)
    }

    @Test(arguments: API.allCases)
    func `turn 1 entire prefix including timestamped user message tools and reply is byte-identical in turn 2`(_ api: API) async throws {
        let turn1Round1 = try await serializedBody(
            api,
            history: Self.history,
            userText: "What should I pack?",
            timestamp: Self.turnOneTime,
        )

        // Multi-round tool loop in Turn 1 appends tool call + tool result without touching Turn 1's timestamp.
        var turn1Round2Messages = Self.history
        await ConversationSystemPromptBuilder.appendMessages(
            to: &turn1Round2Messages,
            input: .init(
                userText: "What should I pack?",
                modelName: "test-model",
                modelWillExecuteTools: true,
                userMessageTimestamp: Self.turnOneTime,
            ),
            dependencies: dependencies(),
        )
        let turn1ToolCall: ChatRequestBody.Message = .assistant(
            content: nil,
            toolCalls: [.init(id: "call_weather", function: .init(name: "web_scraper", arguments: #"{"url":"https://example.com/weather"}"#))],
        )
        let turn1ToolResult: ChatRequestBody.Message = .tool(content: .text("Rainy, 12C"), toolCallID: "call_weather")
        turn1Round2Messages.append(turn1ToolCall)
        turn1Round2Messages.append(turn1ToolResult)
        let turn1Round2 = try encode(api, ChatRequestBody(messages: turn1Round2Messages, tools: toolDefinitions(mcpTools: Self.mcpTools)))

        // Turn 2 happens later (even the next day) and replays Turn 1's frozen timestamped user message + tools + reply.
        let turn1ReplayedUser = ChatRequestBody.Message.user(
            content: .text(ConversationSystemPromptBuilder.userMessageText(
                "What should I pack?",
                timestamp: Self.turnOneTime,
                timestampFormatter: { "Current Time: \($0)" },
            )),
        )
        let turn2 = try await serializedBody(
            api,
            history: Self.history + [
                turn1ReplayedUser,
                turn1ToolCall,
                turn1ToolResult,
                .assistant(content: .text("Pack a raincoat.")),
            ],
            userText: "What about shoes?",
            timestamp: Self.turnTwoTime,
        )

        // Every byte through the end of Turn 1's user message ("What should I pack?") matches in both
        // Turn 1 Round 2 and Turn 2!
        let turn1UserEnd = try #require(turn1Round1.range(of: Data("What should I pack?".utf8))).upperBound
        #expect(commonPrefixLength(turn1Round1, turn1Round2) >= turn1UserEnd)
        #expect(commonPrefixLength(turn1Round1, turn2) >= turn1UserEnd)

        // Every byte through Turn 1's tool result ("Rainy, 12C") in Turn 1 Round 2 is also a byte-identical
        // prefix of Turn 2!
        let turn1ToolEnd = try #require(turn1Round2.range(of: Data("Rainy, 12C".utf8))).upperBound
        #expect(commonPrefixLength(turn1Round2, turn2) >= turn1ToolEnd)

        // For Responses API, `instructions` (system + runtime info + tool guidance) is also byte-identical.
        if api == .responses {
            let instructions1 = try #require(jsonObject(turn1Round1)["instructions"] as? String)
            let instructions2 = try #require(jsonObject(turn2)["instructions"] as? String)
            #expect(instructions1 == instructions2)
        }
    }

    @Test
    @MainActor
    func `conversation session replay matches turn 1 user message bytes on turn 2`() async throws {
        let conversation = sdb.conversationMake { $0.update(\.title, to: "Cache Replay \(UUID().uuidString.prefix(8))") }
        defer { ConversationManager.shared.deleteConversation(identifier: conversation.id) }
        let session = ConversationSessionManager.shared.session(for: conversation.id)

        session.appendNewMessage(role: .system) { $0.update(\.document, to: Self.storedPrompt) }

        // Turn 1: build from history, record frozen timestamp, append current user message.
        var turn1Messages: [ChatRequestBody.Message] = []
        await session.buildInitialRequestMessages(
            &turn1Messages,
            [],
            contextPlacement: .finalUserMessage,
            includeDynamicSystemInfo: true,
        )
        let user1 = session.appendNewMessage(role: .user) { $0.update(\.document, to: "What should I pack?") }
        session.recordPromptTimestamp(Self.turnOneTime, on: user1)
        await ConversationSystemPromptBuilder.appendMessages(
            to: &turn1Messages,
            input: .init(
                userText: "What should I pack?",
                modelName: "test-model",
                modelWillExecuteTools: true,
                userMessageTimestamp: Self.turnOneTime,
            ),
            dependencies: .init(
                runtimeSystemInfoProvider: { ConversationSystemPromptBuilder.runtimeSystemInfo(modelName: $0, localeIdentifier: "en_US") },
                messageTimestampProvider: { ConversationSystemPromptBuilder.messageTimestampContext($0) },
            ),
        )
        session.appendNewMessage(role: .assistant) { $0.update(\.document, to: "Pack a raincoat.") }

        // Turn 2: replay stored messages + append Turn 2 with a later timestamp.
        var turn2Messages: [ChatRequestBody.Message] = []
        await session.buildInitialRequestMessages(
            &turn2Messages,
            [],
            contextPlacement: .finalUserMessage,
            includeDynamicSystemInfo: true,
        )
        let user2 = session.appendNewMessage(role: .user) { $0.update(\.document, to: "What about shoes?") }
        session.recordPromptTimestamp(Self.turnTwoTime, on: user2)
        await ConversationSystemPromptBuilder.appendMessages(
            to: &turn2Messages,
            input: .init(
                userText: "What about shoes?",
                modelName: "test-model",
                modelWillExecuteTools: true,
                userMessageTimestamp: Self.turnTwoTime,
            ),
            dependencies: .init(
                runtimeSystemInfoProvider: { ConversationSystemPromptBuilder.runtimeSystemInfo(modelName: $0, localeIdentifier: "en_US") },
                messageTimestampProvider: { ConversationSystemPromptBuilder.messageTimestampContext($0) },
            ),
        )

        #expect(turn2Messages.count == turn1Messages.count + 2)
        for api in API.allCases {
            let turn1Prefix = try encode(api, ChatRequestBody(messages: turn1Messages))
            let turn2Prefix = try encode(api, ChatRequestBody(messages: Array(turn2Messages.prefix(turn1Messages.count))))
            #expect(turn2Prefix == turn1Prefix)
        }
    }

    @Test
    func `fixed runtime info stays in system prompt and timestamp rides on user messages`() async throws {
        let completions = try jsonObject(
            await serializedBody(.completions, userText: "What should I pack?", timestamp: Self.turnOneTime),
        )
        let messages = try #require(completions["messages"] as? [[String: Any]])
        let systemMessages = messages.filter { $0["role"] as? String == "system" }
        #expect(systemMessages.count == 1)
        #expect(messages.first?["role"] as? String == "system")
        let system = try #require(systemMessages.first?["content"] as? String)
        #expect(system.hasPrefix(Self.storedPrompt))
        #expect(system.contains("test-model"))
        #expect(system.contains("en_US"))
        #expect(system.contains(ConversationSystemPromptBuilder.toolGuidance))
        #expect(!system.contains(Self.turnOneTime))

        // Text-only user messages, the final one included, go out as plain
        // strings: timestamp context block, blank line, the user's text.
        let userMessages = messages.filter { $0["role"] as? String == "user" }
        #expect(userMessages.count == 2)
        #expect(userMessages.allSatisfy { $0["content"] is String })
        let finalText = try #require(messages.last?["content"] as? String)
        #expect(finalText.hasPrefix(ConversationSystemPromptBuilder.contextSectionOpening + "\n"))
        #expect(finalText.contains(Self.turnOneTime))
        #expect(!finalText.contains("test-model"))
        #expect(finalText.hasSuffix(ConversationSystemPromptBuilder.contextSectionClosing + "\n\nWhat should I pack?"))

        let responses = try jsonObject(
            await serializedBody(.responses, userText: "What should I pack?", timestamp: Self.turnOneTime),
        )
        let instructions = try #require(responses["instructions"] as? String)
        #expect(instructions == system)
        let input = try #require(responses["input"] as? [[String: Any]])
        let finalContent = try #require(input.last?["content"] as? [[String: Any]])
        #expect(finalContent.count == 1)
        #expect(finalContent.first?["text"] as? String == finalText)
    }

    @Test(arguments: API.allCases)
    func `tool list keeps registry order then sorted MCP tools`(_ api: API) throws {
        let shuffled = try serializedTools(api, mcpTools: [
            Self.mcpTools[3], Self.mcpTools[0], Self.mcpTools[2], Self.mcpTools[1],
        ])
        let ordered = try serializedTools(api, mcpTools: Self.mcpTools)
        #expect(shuffled == ordered)

        let tools = try #require(jsonObject(ordered)["tools"] as? [[String: Any]])
        let names = tools.compactMap { tool in
            // Chat Completions nests the name under `function`, Responses does not.
            ((tool["function"] as? [String: Any])?["name"] as? String) ?? (tool["name"] as? String)
        }
        let builtInTools: [any ModelTool] = [MTWebScraperTool(), MTQueryCalendarTool()]
        let builtIns = builtInTools.compactMap(\.definition.functionName)
        #expect(names == builtIns + ["fetch_page", "search", "add_event", "list_events"])
    }

    @Test
    func `MCP tools sort by server and then tool name`() {
        let expected = Self.mcpTools.map { "\($0.serverName)/\($0.name)" }
        let permutations: [[MCPToolInfo]] = [
            Self.mcpTools,
            Array(Self.mcpTools.reversed()),
            [Self.mcpTools[2], Self.mcpTools[0], Self.mcpTools[3], Self.mcpTools[1]],
        ]
        for permutation in permutations {
            let sorted = MCPService.sortedForListing(permutation)
            #expect(sorted.map { "\($0.serverName)/\($0.name)" } == expected)
        }
    }
}

// MARK: - Fixtures

private extension PromptCacheStabilityTests {
    static let turnOneTime = "2026-12-09 22:52 Wednesday (Asia/Shanghai, GMT+08:00)"
    static let turnTwoTime = "2026-12-10 08:15 Thursday (Asia/Shanghai, GMT+08:00)"
    static let storedPrompt = "You are a helpful assistant. Chat was created at 2026-11-11 09:41 Wednesday GMT+08:00."

    /// How the final user message, carrying context, starts once encoded
    /// with sorted keys: a plain string for Chat Completions, a single
    /// `input_text` part for Responses.
    static func finalMessageOpening(_ api: API) -> String {
        let opening = switch api {
        case .completions: "{\"content\":\""
        case .responses: "{\"content\":[{\"text\":\""
        }
        return opening + ConversationSystemPromptBuilder.contextSectionOpening
    }

    static var history: [ChatRequestBody.Message] { [
        .system(content: .text(storedPrompt)),
        .user(content: .text("Plan a weekend in Kyoto.")),
        .assistant(content: nil, toolCalls: [
            .init(id: "call_1", function: .init(name: "web_scraper", arguments: #"{"url":"https://example.com/kyoto"}"#)),
        ]),
        .tool(content: .text("Kyoto travel guide"), toolCallID: "call_1"),
        .assistant(content: .text("Here is a plan.")),
    ] }

    /// Already in listing order: server name, then tool name.
    static var mcpTools: [MCPToolInfo] { [
        mcpTool("fetch_page", server: "alpha.example.com", properties: ["url", "max_length", "format"]),
        mcpTool("search", server: "alpha.example.com", properties: ["query", "limit"]),
        mcpTool("add_event", server: "zeta.example.com", properties: ["title", "start", "end", "all_day"]),
        mcpTool("list_events", server: "zeta.example.com", properties: ["from", "to"]),
    ] }

    static func mcpTool(_ name: String, server: String, properties: [String]) -> MCPToolInfo {
        var schemaProperties: [String: Value] = [:]
        for property in properties {
            schemaProperties[property] = .object(["type": .string("string"), "description": .string(property)])
        }
        return MCPToolInfo(
            name: name,
            description: "\(name) on \(server)",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object(schemaProperties),
                "required": .array(properties.map { .string($0) }),
            ]),
            serverID: "server-\(server)",
            serverName: server,
        )
    }

    func dependencies() -> ConversationSystemPromptBuilder.Dependencies {
        .init(
            runtimeSystemInfoProvider: { modelName in
                ConversationSystemPromptBuilder.runtimeSystemInfo(
                    modelName: modelName,
                    localeIdentifier: "en_US",
                )
            },
            messageTimestampProvider: { timestamp in
                "Current Time: \(timestamp)"
            },
        )
    }

    func toolDefinitions(mcpTools: [MCPToolInfo]) -> [ChatRequestBody.Tool] {
        let mcp = MCPService.sortedForListing(mcpTools).map {
            MCPTool(toolInfo: $0, mcpService: MCPService.shared) as any ModelTool
        }
        let builtIns: [any ModelTool] = [MTWebScraperTool(), MTQueryCalendarTool()]
        return ModelToolSet(tools: builtIns + mcp).definitions ?? []
    }

    func serializedBody(
        _ api: API,
        history: [ChatRequestBody.Message] = Self.history,
        userText: String,
        timestamp: String,
        mcpTools: [MCPToolInfo] = Self.mcpTools,
    ) async throws -> Data {
        var messages = history
        await ConversationSystemPromptBuilder.appendMessages(
            to: &messages,
            input: .init(
                userText: userText,
                modelName: "test-model",
                modelWillExecuteTools: true,
                userMessageTimestamp: timestamp,
            ),
            dependencies: dependencies(),
        )
        return try encode(api, ChatRequestBody(messages: messages, tools: toolDefinitions(mcpTools: mcpTools)))
    }

    func serializedTools(_ api: API, mcpTools: [MCPToolInfo]) throws -> Data {
        try encode(api, ChatRequestBody(
            messages: [.user(content: .text("hello"))],
            tools: toolDefinitions(mcpTools: mcpTools),
        ))
    }

    func encode(_ api: API, _ body: ChatRequestBody) throws -> Data {
        let request: URLRequest
        switch api {
        case .completions:
            let client = RemoteCompletionsChatClient(
                model: "test-model",
                baseURL: "https://example.com",
                path: "/v1/chat/completions",
                apiKey: "test-key",
            )
            request = try client.makeURLRequest(body: client.resolve(body: body, stream: true))
        case .responses:
            let client = RemoteResponsesChatClient(
                model: "test-model",
                baseURL: "https://example.com",
                path: "/v1/responses",
                apiKey: "test-key",
            )
            request = try client.makeURLRequest(body: client.resolve(body: body, stream: true))
        }
        return try #require(request.httpBody)
    }

    func jsonObject(_ data: Data) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func commonPrefixLength(_ lhs: Data, _ rhs: Data) -> Int {
        zip(lhs, rhs).prefix { $0 == $1 }.count
    }

    func commonSuffixLength(_ lhs: Data, _ rhs: Data) -> Int {
        zip(lhs.reversed(), rhs.reversed()).prefix { $0 == $1 }.count
    }
}

private extension ChatRequestBody.Tool {
    var functionName: String? {
        switch self {
        case let .function(name, _, _, _): name
        }
    }
}
