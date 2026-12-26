@testable import ChatClientKit
@preconcurrency @testable import FlowDown
import Foundation
@testable import Storage
import Testing

/// Everything that is not a chat (titles, templates, rewriting, Shortcuts, the model check) goes through ChatClientKit: the
/// same requests, tokens and words.
@Suite(.serialized, .globalAppState)
struct SubscriptionRequestInferTests {
    typealias T = SubscriptionTest
    typealias Events = SubscriptionEvents
    typealias Call = KWWKToolBridgeTests.Call
    typealias Refusal = SubscriptionRequestClientTests.Refusal

    private static let input: [ChatRequestBody.Message] = [.system(content: .text("Be brief.")), .user(content: .text("Hi."))]

    /// Runs as Shortcuts does; what arrived and the error it ended with.
    private static func stream(_ manager: ModelManager, _ input: [ChatRequestBody.Message], failsOnCollectedErrors: Bool = true) async -> (text: String, error: (any Error)?) {
        var text = ""
        do {
            for try await chunk in try await manager.streamingInfer(with: T.chat, input: input, failsOnCollectedErrors: failsOnCollectedErrors, throttleForUI: false) {
                if case let .text(piece) = chunk { text += piece }
            }
            return (text, nil)
        } catch { return (text, error) }
    }

    @Test @MainActor
    func `a request with tools, history and a limit goes out as the provider takes it`() async throws {
        let calls = [Call("call_a", "lookup", #"{"query":"a"}"#), Call("call_b", "lookup", #"{"query":"b"}"#)]
        let server = SubscriptionServer([.events(Events.reply([Events.reasoningItem(0, sealed: "SEALED")] + calls.map(Events.callItem)))]), tokens = FakeSubscriptionTokens()
        try await T.with(tokens: tokens, server: server) { manager in
            let history: [ChatRequestBody.Message] = Self.input + [
                .assistant(content: .text("Let me see."), toolCalls: [.init(id: "call_1", function: .init(name: "lookup", arguments: "{}"))]),
                .tool(content: .text("Found."), toolCallID: "call_1"), .system(content: .text("Go on.")),
            ]
            let response = try await manager.infer(with: T.chat, maxCompletionTokens: 64, input: history, tools: [PromptCacheTools.lookup.definition], toolChoice: .function(name: "lookup"))
            #expect(response.tools.map(\.name) == ["lookup", "lookup"] && response.tools.map(\.id) == ["call_a", "call_b"], "\(response.tools)")
            #expect(response.tools.map(\.args) == [#"{"query":"a"}"#, #"{"query":"b"}"#] && response.reasoning == "Thinking 0.")

            let request = try #require(server.requests.first)
            #expect(server.requests.count == 1 && tokens.asked == [T.accountID])
            #expect(request.body["tool_choice"] as? String == "required")
            var body = request.body
            body["tool_choice"] = nil
            T.expectAccepted(.init(url: request.url, method: request.method, headers: request.headers, data: try JSONSerialization.data(withJSONObject: body)), token: "token-1")
            #expect(request.body["instructions"] as? String == "Be brief.\n\nGo on." && T.functions(request) == ["lookup"])
            #expect(request.input.map { $0["type"] as? String } == ["message", "message", "function_call", "function_call_output"])
        }
    }

    @Test @MainActor
    func `the title of a conversation comes from the same requests`() async throws {
        let server = SubscriptionServer([.events(Events.calls([Call("call_1", ConversationMetadataToolCall.name, #"{"title":"A Greeting","icon":"👋"}"#)]))])
        try await T.with(server: server) { _ in
            try await ConvTest.withSession(modelID: T.chat, setChatModel: true) { _, session in
                ConvTest.append(session, .user, "Hello.")
                ConvTest.append(session, .assistant, "Hi, how are you?")
                #expect(await session.generateConversationMetadata() == ConversationMetadata(title: "A Greeting", icon: "👋"))
                let request = try #require(server.requests.first)
                T.expectAccepted(request, token: "token-1")
                #expect(T.functions(request) == [ConversationMetadataToolCall.name] && server.requests.count == 1)
            }
        }
    }

    @Test @MainActor
    func `Shortcuts: a picture goes out, a sound does not, and a refused token is replaced`() async throws {
        let server = SubscriptionServer([.status(401, ""), .events(Events.text("A square."))]), tokens = FakeSubscriptionTokens()
        try await T.with(tokens: tokens, server: server) { manager in
            let url = try #require(URL(string: "data:image/png;base64,AAAA"))
            let input: [ChatRequestBody.Message] = [.user(content: .parts([.text("What is this?"), .imageURL(url), .audioBase64("AAAA", format: "wav")]))]
            let (text, error) = await Self.stream(manager, input)
            #expect(text == "A square." && error == nil)
            #expect(tokens.asked == [T.accountID, "\(T.accountID) replacing token-1"] && server.requests.count == 2)
            let request = try #require(server.requests.last)
            T.expectAccepted(request, token: "token-2")
            #expect((request.input[0]["content"] as? [[String: Any]])?.map { $0["type"] as? String } == ["input_text", "input_image"])
        }
    }

    @Test @MainActor
    func `the model check passes on an answer and says why it does not`() async throws {
        func check(_ manager: ModelManager) async -> String? {
            guard let model = manager.cloudModel(identifier: T.chat) else { return "No such model." }
            let result = await withCheckedContinuation { continuation in manager.testCloudModel(model) { continuation.resume(returning: $0) } }
            if case let .failure(error) = result { return error.localizedDescription }
            return nil
        }
        let server = SubscriptionServer([.events(Events.text("YES")), .status(429, Events.errorBody(code: SubscriptionRequestFailure.usageLimitCode))])
        try await T.with(server: server) { manager in
            #expect(await check(manager) == nil)
            #expect(await check(manager) == SubscriptionError.usageLimitReached(.chatGPT).errorDescription)
            #expect(server.requests.count == 2)
            for (index, request) in server.requests.enumerated() { T.expectAccepted(request, token: "token-\(index + 1)") }
        }
        try await T.with(server: server, problem: .signInExpired(.chatGPT)) { manager in
            #expect(await check(manager) == SubscriptionError.signInExpired(.chatGPT).errorDescription)
            #expect(server.requests.count == 2, "no request without a sign-in")
        }
    }

    @Test(arguments: Refusal.all) @MainActor
    func `every refusal is an error in FlowDown's words, also after half an answer`(_ refusal: Refusal) async throws {
        let code = try #require(refusal.code), text = try #require(refusal.error.errorDescription)
        let refused: [SubscriptionServer.Answer] = Array(repeating: .status(refusal.status, refusal.body), count: refusal.status == 401 ? 2 : 1)
        let half = SubscriptionServer.Answer.events(Events.failed(code: code, after: "Half an answer"))
        let server = SubscriptionServer(refused + refused + [half, half])
        try await T.with(server: server) { manager in
            await #expect { try await manager.infer(with: T.chat, input: Self.input) } throws: { $0.localizedDescription == text }
            let before = await Self.stream(manager, Self.input)
            #expect(before.text.isEmpty && before.error?.localizedDescription == text, "\(before)")
            #expect(server.requests.count == refused.count * 2)
            await #expect { try await manager.infer(with: T.chat, input: Self.input) } throws: { $0.localizedDescription == text }
            // Compressing a conversation does not ask to fail on such an error; half an answer is not one all the same.
            let after = await Self.stream(manager, Self.input, failsOnCollectedErrors: false)
            #expect(after.text == "Half an answer" && after.error?.localizedDescription == text, "\(after)")
            #expect(server.requests.count == refused.count * 2 + 2, "nothing is asked again")
        }
    }

    @Test @MainActor
    func `an answer cut off before its end is an error`() async throws {
        let cut = Array(Events.text("Half an answer").dropLast())
        let server = SubscriptionServer([.events(cut), .lost(cut)])
        try await T.with(server: server) { manager in
            let text = SubscriptionError.temporarilyUnavailable(.chatGPT).errorDescription
            await #expect { try await manager.infer(with: T.chat, input: Self.input) } throws: { $0.localizedDescription == text }
            await #expect(throws: (any Error).self) { try await manager.infer(with: T.chat, input: Self.input) }
        }
    }

    @Test @MainActor
    func `without a token nothing goes out`() async throws {
        let server = SubscriptionServer()
        try await T.with(tokens: nil, server: server) { manager in
            let text = SubscriptionError.signInRequired(.chatGPT).errorDescription
            await #expect { try await manager.infer(with: T.chat, input: Self.input) } throws: { $0.localizedDescription == text }
        }
        try await T.with(tokens: FakeSubscriptionTokens(failures: [SubscriptionError.keychainUnavailable]), server: server) { manager in
            #expect(await Self.stream(manager, Self.input).error?.localizedDescription == SubscriptionError.keychainUnavailable.errorDescription)
            #expect(manager.subscriptionRequestClient(forModel: UUID().uuidString) == nil, "no other model's requests go this way")
        }
        #expect(server.requests.isEmpty)
    }
}
