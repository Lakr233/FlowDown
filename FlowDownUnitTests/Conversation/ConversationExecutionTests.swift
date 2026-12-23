@testable import ChatClientKit
@preconcurrency @testable import FlowDown
import Foundation
import os
import Storage
import Testing

@Suite(.serialized, .globalAppState)
struct ConversationExecutionTests {
    @Test @MainActor
    func cancelBeforeFirstToken_throwsUserCancellation() async throws {
        try await ConvTest.withSession { _, session in
            let service = ChatServiceSpy(streamHandler: { _ in
                AnyAsyncSequence(AsyncStream<ChatResponseChunk> { continuation in
                    Task {
                        try? await Task.sleep(for: .seconds(10))
                        continuation.finish()
                    }
                })
            })
            try await ConvTest.withChatService(service) {
                let round = Task { @MainActor in
                    var requestMessages: [ChatRequestBody.Message] = [.user(content: .text("Hello"))]
                    _ = try await session.doMainInferenceOnce("unit-test-model", &requestMessages, .empty, false, false)
                }
                try await ConvTest.waitUntil { !service.receivedBodies.isEmpty }
                round.cancel()
                await #expect(throws: InferenceUserCancellationError.self) { try await round.value }
            }
        }
    }

    @Test @MainActor
    func reasoningThenUnknownToolCall_reportsToModelWithoutPlaceholder() async throws {
        let reasoning = "Checking the forecast first."
        try await runToolRound(chunks: [.reasoning(reasoning), .tool(ToolRequest(name: "unit_test_missing_tool", args: "{}"))]) { session, ranTools, requestMessages in
            #expect(ranTools)
            guard requestMessages.count == 3,
                  case let .assistant(content, toolCalls, sentReasoning) = requestMessages[1],
                  case let .tool(.text(resultText), toolCallID) = requestMessages[2]
            else {
                Issue.record("expected the assistant tool-call turn followed by its text result")
                return
            }
            let sentAnyContent = content != nil
            #expect(!sentAnyContent && toolCalls?.count == 1 && sentReasoning == reasoning)
            #expect(toolCallID == toolCalls?.first?.id && resultText.contains("unit_test_missing_tool"))

            let assistant = try #require(session.messages.last { $0.role == .assistant })
            let toolRow = try #require(session.messages.last { $0.role == .toolHint })
            #expect(!assistant.document.isEmpty && toolRow.toolStatus.state == ToolCallState.failed)
            #expect(await assistantTurns(replaying: session) == [AssistantTurn(content: nil, toolCallCount: 1, reasoning: reasoning)])

            session.discard(messageIdentifier: toolRow.objectId)
            #expect(await assistantTurns(replaying: session) == [AssistantTurn(content: assistant.document, toolCallCount: 0, reasoning: reasoning)])

            assistant.update(\.document, to: "Edited answer")
            #expect(await assistantTurns(replaying: session) == [AssistantTurn(content: "Edited answer", toolCallCount: 0, reasoning: reasoning)])
        }
    }

    @Test @MainActor
    func toolCallExtraFields_echoInFollowUpAndReplayFromStorage() async throws {
        let extraFields: [String: AnyCodingValue] = ["extra_content": ["google": ["thought_signature": "unit-test-signature"]]]
        let signed = try await followUpToolCall(for: ToolRequest(id: "call_signed", name: "unit_test_missing_tool", args: "{}", extraFields: extraFields))
        #expect(signed.live.extraFields == extraFields && signed.stored == extraFields && signed.replaysAsSent)
        let google = (try ConvTest.jsonObject(JSONEncoder().encode(signed.replayed))["extra_content"] as? [String: Any])?["google"] as? [String: Any]
        #expect(google?["thought_signature"] as? String == "unit-test-signature" && signed.requestKeys == ["args", "id", "name"])

        let plain = try await followUpToolCall(for: ToolRequest(id: "call_plain", name: "unit_test_missing_tool", args: "{}"))
        #expect(plain.live.extraFields == nil && plain.stored == nil && plain.replaysAsSent && plain.requestKeys == ["args", "id", "name"])
        let plainJSON = try ConvTest.jsonObject(JSONEncoder().encode(plain.replayed))
        #expect(Set(plainJSON.keys) == ["id", "type", "function"])
    }

    /// The main thread reads rows whenever it likes (the message list, the menus), so a round of calls must change them
    /// there too, but not run its tools there.
    @Test @MainActor
    func `a round of tool calls changes its rows on the main thread and runs the tools off it`() async throws {
        let probe = ThreadProbeTool()
        let calls = ["unit_test_missing_tool", probe.functionName].map { ToolRequest(name: $0, args: "{}") }
        try await ConvTest.withSession { _, session in
            try await ConvTest.withChatService(ConvTest.streamingSpy([.reasoning("Checking."), .text("Calling.")] + calls.map { .tool($0) })) {
                session.currentTask = Task {}
                defer { session.currentTask = nil }
                var requestMessages: [ChatRequestBody.Message] = [.user(content: .text("Weather?"))]
                let ranTools = try await session.doMainInferenceOnce("unit-test-model", &requestMessages, ModelToolSet(tools: [probe]), true, false)
                #expect(ranTools)
            }
            let states = session.messages.filter { $0.role == .toolHint }.map(\.toolStatus.state)
            #expect(states == [ToolCallState.failed, ToolCallState.succeeded])
        }
        #expect(probe.rowAddedOnMain == [true])
        #expect(probe.ranOnMain == [false])
    }

    @Test @MainActor
    func reasoningPlaceholderFollowedByHint_replaysItsText() async throws {
        try await ConvTest.withSession { _, session in
            let reasoning = "Checking the forecast first."
            ConvTest.append(session, .user, "Weather?")
            let assistant = ConvTest.append(session, .assistant, "Thinking finished without output any content.", reasoning: reasoning)
            session.markDocumentAsPlaceholder(assistant)
            ConvTest.append(session, .hint, "User cancelled the operation.")
            ConvTest.append(session, .user, "Try again.")
            #expect(await assistantTurns(replaying: session) == [AssistantTurn(content: assistant.document, toolCallCount: 0, reasoning: reasoning)])
        }
    }

    @Test @MainActor
    func webSearchRowWithoutToolRequest_andRetryAfterToolAttachments() async throws {
        try await ConvTest.withSession { _, session in
            ConvTest.append(session, .user, "First question")
            ConvTest.append(session, .webSearch)
            ConvTest.append(session, .assistant, "First answer")
            ConvTest.append(session, .user, "Second question")
            let texts = await ConvTest.replay(session).compactMap { message -> String? in
                switch message {
                case let .user(.text(value), _): value
                case let .assistant(.text(value)?, _, _): value
                default: nil
                }
            }
            #expect(texts == ["First question", "First answer", "Second question"])
        }
        try await ConvTest.withSession { _, session in
            let question = ConvTest.append(session, .user, "Take a screenshot")
            ConvTest.append(session, .assistant, "Calling the tool.")
            ConvTest.append(session, .toolHint)
            let holder = ConvTest.append(session, .user, "Collected 1 attachments from tool Screenshot.")
            session.markAsAttachmentHolder(holder)
            let answer = ConvTest.append(session, .assistant, "Here is the screenshot.")
            #expect(session.nearestUserMessage(beforeOrEqual: answer.objectId)?.objectId == question.objectId)
            #expect(session.nearestUserMessage(beforeOrEqual: holder.objectId)?.objectId == question.objectId)
        }
    }

    @Test @MainActor
    func `trim keeps current user message, throws when un-evictable, evicts tool pairs, and strips context tag in summaries`() async throws {
        try await ConvTest.withSession { _, session in
            let filler = String(repeating: "previous conversation content. ", count: 400)
            let (trimmed, kept) = try await trim([
                .system(content: .text("You are a helpful assistant.")),
                .user(content: .text(filler)),
                .assistant(content: .text(filler)),
                .user(content: .text("What is the capital of France?")),
            ], session)
            #expect(trimmed && kept.count == 2)
            guard case .system = kept[0], case let .user(.text(text), _) = kept[1] else {
                Issue.record("expected system and final user message to survive trim")
                return
            }
            #expect(text == "What is the capital of France?")

            let systemFiller = String(repeating: "system prompt segment. ", count: 400)
            let (threw, intact) = try await ConvTest.runOffMain {
                var messages: [ChatRequestBody.Message] = [.system(content: .text(systemFiller)), .user(content: .text("Hello"))]
                do {
                    _ = try session.removeOutOfContextContents(&messages, nil, 64, preservesReasoning: false)
                    return (false, messages)
                } catch {
                    return (true, messages)
                }
            }
            #expect(threw && intact.count == 2)
            guard case .user = intact[1] else {
                Issue.record("the failed trim must leave the user message in place")
                return
            }

            let (trimmedTools, afterTools) = try await trim([
                .system(content: .text("You are a helpful assistant.")),
                .user(content: .text(filler)),
                .assistant(content: .text(filler), toolCalls: [.init(id: "call_1", function: .init(name: "lookup", arguments: "{}"))]),
                .tool(content: .text("Sunny."), toolCallID: "call_1"),
                .assistant(content: .text("It is sunny.")),
                .user(content: .text("What about tomorrow?")),
            ], session)
            #expect(trimmedTools)
            #expect(!afterTools.contains {
                if case .tool = $0 { return true }
                return false
            })
            guard case .user = afterTools.last else {
                Issue.record("expected the final user message to survive the trim")
                return
            }

            let detailFiller = String(repeating: "extra detail about packing. ", count: 250)
            let stampedUser = ConversationSystemPromptBuilder.userMessageText("Plan a trip to Kyoto.\n\(detailFiller)", timestamp: ConvTest.sampleTimestamp)
            let (trimmedStamped, summarized) = try await trim([
                .system(content: .text("You are a helpful assistant.")),
                .user(content: .text(stampedUser)),
                .assistant(content: .text("Sure, here is a Kyoto itinerary.\n\(detailFiller)")),
                .user(content: .text("What about Osaka?")),
            ], session)
            #expect(trimmedStamped)
            let summaryText = try #require(summarized.compactMap { message -> String? in
                if case let .system(.text(text), _) = message, text.contains("summarized due to context length") { return text }
                return nil
            }.first)
            #expect(summaryText.contains("user: Plan a trip to Kyoto.") && !summaryText.contains("user: <context>"))
        }
    }

    @Test
    func `reasoning is excluded from the token estimate unless the model preserves thinking`() async throws {
        let messages: [ChatRequestBody.Message] = [.assistant(content: .text("short answer"), reasoning: String(repeating: "let me think about this step by step. ", count: 200))]
        let withReasoning = try await ConvTest.runOffMain { ModelManager.shared.calculateEstimateTokensUsingCommonEncoder(input: messages, tools: [], includingReasoning: true) }
        let withoutReasoning = try await ConvTest.runOffMain { ModelManager.shared.calculateEstimateTokensUsingCommonEncoder(input: messages, tools: [], includingReasoning: false) }
        #expect(withReasoning > withoutReasoning + 100)
    }

    /// Notes whether each call's row was added on the main thread (`transcriptRole` is read for it) and where it ran.
    private final class ThreadProbeTool: ModelTool, @unchecked Sendable {
        private let threads = OSAllocatedUnfairLock<(row: [Bool], run: [Bool])>(initialState: ([], []))
        var rowAddedOnMain: [Bool] { threads.withLock { $0.row } }
        var ranOnMain: [Bool] { threads.withLock { $0.run } }

        var definition: ChatRequestBody.Tool { .function(name: "unit_test_thread_probe", description: "Probe", parameters: ["type": "object", "properties": [:]], strict: false) }
        var interfaceName: String { "Thread Probe" }
        var interfaceIcon: String { "hammer" }
        var transcriptRole: Message.Role {
            let isMain = Thread.isMainThread
            threads.withLock { $0.row.append(isMain) }
            return .toolHint
        }

        func execute(_: ModelToolArguments, context _: ModelToolContext) async throws -> ModelToolOutput {
            noteRun()
            return ModelToolOutput(text: "done")
        }

        private func noteRun() {
            let isMain = Thread.isMainThread
            threads.withLock { $0.run.append(isMain) }
        }
    }

    private struct AssistantTurn: Equatable {
        let content: String?
        let toolCallCount: Int
        let reasoning: String?
    }

    private func trim(_ messages: [ChatRequestBody.Message], _ session: ConversationSession, limit: Int = 512) async throws -> (Bool, [ChatRequestBody.Message]) {
        try await ConvTest.runOffMain {
            var copy = messages
            let trimmed = try session.removeOutOfContextContents(&copy, nil, limit, preservesReasoning: false)
            return (trimmed, copy)
        }
    }

    @MainActor
    private func runToolRound(chunks: [ChatResponseChunk], _ verify: @MainActor (ConversationSession, Bool, [ChatRequestBody.Message]) async throws -> Void) async throws {
        try await ConvTest.withSession { _, session in
            try await ConvTest.withChatService(ConvTest.streamingSpy(chunks)) {
                var requestMessages: [ChatRequestBody.Message] = [.user(content: .text("Weather?"))]
                session.currentTask = Task {}
                defer { session.currentTask = nil }
                let ranTools = try await session.doMainInferenceOnce("unit-test-model", &requestMessages, .empty, true, false)
                try await verify(session, ranTools, requestMessages)
            }
        }
    }

    @MainActor
    private func assistantTurns(replaying session: ConversationSession) async -> [AssistantTurn] {
        ChatRequest.mergeAssistantMessages(await ConvTest.replay(session)).compactMap { message in
            guard case let .assistant(content, toolCalls, reasoning) = message else { return nil }
            let text: String? = switch content {
            case let .text(value)?: value
            case let .parts(parts)?: parts.joined(separator: "\n")
            case nil: nil
            }
            return AssistantTurn(content: text, toolCallCount: toolCalls?.count ?? 0, reasoning: reasoning)
        }
    }

    private struct FollowUpToolCall {
        let live: ChatRequestBody.Message.ToolCall
        let replayed: ChatRequestBody.Message.ToolCall
        let stored: [String: AnyCodingValue]?
        let requestKeys: Set<String>

        var replaysAsSent: Bool {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            return (try? encoder.encode(replayed)) == (try? encoder.encode(live))
        }
    }

    /// The call as the follow-up request carries it, as a later turn replays it from storage, and what the tool row stores.
    @MainActor
    private func followUpToolCall(for request: ToolRequest) async throws -> FollowUpToolCall {
        var result: FollowUpToolCall?
        try await runToolRound(chunks: [.tool(request)]) { session, _, requestMessages in
            let replay = await ConvTest.replay(session)
            guard requestMessages.count == 3,
                  case let .assistant(_, toolCalls, _) = requestMessages[1],
                  let call = toolCalls?.first,
                  let replayedCall = replay.lazy.compactMap({ message -> ChatRequestBody.Message.ToolCall? in
                      guard case let .assistant(_, calls, _) = message else { return nil }
                      return calls?.first
                  }).first,
                  let row = session.messages.last(where: { $0.role == .toolHint }),
                  let metadata = row.metadata,
                  let stored = try ConvTest.jsonObject(metadata)["tool_request"] as? [String: Any]
            else {
                Issue.record("expected the assistant tool-call turn, its replay and a stored tool row")
                return
            }
            result = FollowUpToolCall(live: call, replayed: replayedCall, stored: session.toolExtraFields(of: row), requestKeys: Set(stored.keys))
        }
        return try #require(result)
    }
}
