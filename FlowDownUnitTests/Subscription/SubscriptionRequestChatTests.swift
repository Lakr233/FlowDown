@testable import ChatClientKit
@preconcurrency @testable import FlowDown
import Foundation
import KWWKAI
@testable import Storage
import Testing

/// A conversation with a model of a subscription, from the composer to the file: the requests kwwk sends are the ones the
/// provider takes, tools run and answer, and what goes wrong is said in FlowDown's words.
@Suite(.serialized, .globalAppState)
struct SubscriptionRequestChatTests {
    typealias S = FDConvSessionTests
    typealias T = SubscriptionTest
    typealias Events = SubscriptionEvents
    typealias Call = KWWKToolBridgeTests.Call

    @MainActor
    static func run(
        tools: [any ModelTool] = [], tokens: (any SubscriptionTokenProviding)? = FakeSubscriptionTokens(), server: SubscriptionServer, problem: SubscriptionError? = nil,
        _ body: @MainActor (S.Harness) async throws -> Void,
    ) async throws {
        try await T.with(tokens: tokens, server: server, problem: problem) { _ in
            try await S.run(tools: tools, dynamicInfo: true, script: S.Script([])) { h in
                h.session.models.chat = T.chat
                h.engine.httpClient = server
                try await body(h)
            }
        }
    }

    @MainActor
    static func send(_ text: String, in h: S.Harness, attachments: [RichEditorView.Object.Attachment] = [], tools: Bool = false) async throws {
        let finished = ConvTest.Flag()
        let queue = DataAreaQueue.conversation(h.conversation.id)
        h.session.doInfere(modelID: T.chat, inputObject: .init(text: text, attachments: attachments, options: [.tools: .bool(tools)])) {
            queue.enqueue { DispatchQueue.main.async { finished.value = true } }
        }
        try await ConvTest.waitUntil(timeout: .seconds(30)) { finished.value }
    }

    /// The bytes of everything the conversation keeps.
    @MainActor
    private static func stored(_ h: S.Harness) throws -> String {
        let files = try #require(FileManager.default.enumerator(at: h.store.packageURL, includingPropertiesForKeys: [.isRegularFileKey]))
        return files.compactMap { $0 as? URL }.compactMap { try? Data(contentsOf: $0) }.map { String(decoding: $0, as: UTF8.self) }.joined()
    }

    private static func types(_ request: SubscriptionServer.Request) -> [String] {
        request.input.map { ($0["role"] as? String).map { "\($0) message" } ?? $0["type"] as? String ?? "" }
    }

    // MARK: Requests

    @Test @MainActor
    func `a conversation: the system prompt as instructions, a picture, and a token for each request`() async throws {
        let server = SubscriptionServer([.events(Events.text("Hello!")), .events(Events.text("A square."))]), tokens = FakeSubscriptionTokens()
        try await Self.run(tokens: tokens, server: server) { h in
            try await Self.send("Hi there.", in: h)
            try await Self.send("What is this?", in: h, attachments: [ConvTest.imageAttachment()])
            #expect(h.records == ["user Hi there.", "system", "assistant stop Hello!", "user What is this? +1 image", "assistant stop A square."], "\(h.records)")
            let requests = server.requests
            try #require(requests.count == 2)
            for (index, request) in requests.enumerated() {
                T.expectAccepted(request, token: "token-\(index + 1)")
                #expect((request.body["instructions"] as? String)?.isEmpty == false && request.body["tools"] == nil)
            }
            #expect(tokens.asked == [T.accountID, T.accountID])
            #expect(Self.types(requests[0]) == ["user message"] && T.texts(requests[0].input[0]).last?.contains("Hi there.") == true)
            // A picture is a message of its own before the question, as for every model.
            #expect(Self.types(requests[1]) == ["user message", "assistant message", "user message", "user message"])
            #expect(requests[1].input.last.map(T.texts)?.last?.contains("What is this?") == true)
            let parts = requests[1].input[2]["content"] as? [[String: Any]] ?? []
            #expect((parts.first { $0["type"] as? String == "input_image" }?["image_url"] as? String)?.hasPrefix("data:image/") == true, "\(parts.map { $0["type"] ?? "" })")

            let reply = try #require(S.replies(h.store.tree).first)
            #expect(reply.fd?.modelId == T.chat && reply.api == KWWKModelFactory.responsesAPI)
        }
    }

    /// Two calls in one reply, with the model's sealed reasoning: both tools run, their results go back with the calls in the
    /// namespace, and the reasoning goes back as it came. The next message starts without it, and no file has it.
    @Test @MainActor
    func `a round of tools: the calls run, and go back with their results and the model's own reasoning`() async throws {
        let calls = [Call("call_a", "lookup", #"{"query":"weather"}"#), Call("call_b", "private_notes")]
        let reasoning = Events.reasoningItem(0, sealed: "SEALED-ONE")
        let server = SubscriptionServer([
            .events(Events.reply([reasoning] + calls.map(Events.callItem))),
            .events(Events.reply([Events.reasoningItem(0, sealed: "SEALED-TWO"), Events.messageItem(1, "Sunny.")])),
            .events(Events.text("Bye.")),
        ])
        try await Self.run(tools: [PromptCacheTools.lookup, PromptCacheTools.privateNotes], server: server) { h in
            try await Self.send("What is the weather?", in: h, tools: true)
            #expect(h.records == [
                "user What is the weather?", "system", "assistant toolUse thinking[Thinking 0.]  calls call_a,call_b", "toolResult call_a Result for weather.",
                "toolResult call_b Secret notes.", "assistant stop thinking[Thinking 0.] Sunny.",
            ], "\(h.records)")
            try await Self.send("Thanks.", in: h, tools: true)

            let requests = server.requests
            try #require(requests.count == 3)
            for (index, request) in requests.enumerated() {
                T.expectAccepted(request, token: "token-\(index + 1)")
                #expect(T.functions(request).sorted() == ["lookup", "private_notes"])
            }
            let second = requests[1].input
            #expect(Self.types(requests[1]) == ["user message", "reasoning", "function_call", "function_call", "function_call_output", "function_call_output"])
            try #require(second.count == 6)
            #expect((second[1] as NSDictionary).isEqual(reasoning as NSDictionary), "\(second[1])")
            #expect(second[2...3].map { $0["call_id"] as? String } == ["call_a", "call_b"] && second[2...3].map { $0["name"] as? String } == ["lookup", "private_notes"])
            #expect(second[2]["arguments"] as? String == #"{"query":"weather"}"#)
            #expect(second[4...5].map { $0["call_id"] as? String } == ["call_a", "call_b"] && second[4...5].map { $0["output"] as? String } == ["Result for weather.", "Secret notes."])
            #expect(Self.types(requests[2]) == ["user message", "function_call", "function_call", "function_call_output", "function_call_output", "assistant message", "user message"])

            for reply in S.replies(h.store.tree) {
                for case let .thinking(thinking) in reply.content { #expect(thinking.thinkingSignature == nil) }
            }
            let stored = try Self.stored(h)
            #expect(stored.contains("Thinking 0.") && !stored.contains("SEALED") && !stored.contains("token-"))
            // The call is kept as any other model's: by the tool's own name, with no namespace.
            let call = try #require(S.replies(h.store.tree).first?.content.compactMap { if case let .toolCall(call) = $0 { call } else { nil } }.first)
            #expect(call.name == "lookup" && call.fd?.argumentsText == #"{"query":"weather"}"# && !stored.contains("namespace"))
        }
    }

    // MARK: Refusals

    @Test @MainActor
    func `an expired token is replaced without the person noticing, a refused one asks to sign in`() async throws {
        let server = SubscriptionServer([.status(401, #"{"detail":"Expired"}"#), .events(Events.text("Hello!")), .status(401, ""), .status(401, "")]), tokens = FakeSubscriptionTokens()
        try await Self.run(tokens: tokens, server: server) { h in
            try await Self.send("Hi.", in: h)
            #expect(h.rows == ["user Hi.", "assistant Hello!"], "\(h.rows)")
            #expect(tokens.asked == [T.accountID, "\(T.accountID) replacing token-1"])
            try await Self.send("Again.", in: h)
            #expect(server.requests.count == 4 && tokens.asked.count == 4)
            #expect(h.rows.last == "assistant " + ReplyErrorDocument.document(for: try #require(SubscriptionError.signInExpired(.chatGPT).errorDescription)), "\(h.rows)")
        }
    }

    @Test(arguments: SubscriptionRequestClientTests.Refusal.all) @MainActor
    func `every refusal is shown in FlowDown's words, before a reply and in the middle of one`(_ refusal: SubscriptionRequestClientTests.Refusal) async throws {
        let code = try #require(refusal.code), rawText = try #require(refusal.error.errorDescription)
        let text = code == SubscriptionContextOverflow.overflowProviderCode
            ? KWWKContextPolicy.formattedOverflowError(rawDetail: rawText)
            : rawText
        let before: [SubscriptionServer.Answer] = Array(repeating: .status(refusal.status, refusal.body), count: refusal.status == 401 ? 2 : 1)
        let server = SubscriptionServer(before + [.events(Events.failed(code: code, after: "Half an answer"))])
        try await Self.run(server: server) { h in
            try await Self.send("Hi.", in: h)
            #expect(server.requests.count == before.count, "nothing is asked again")
            #expect(h.rows == ["user Hi.", "assistant " + ReplyErrorDocument.document(for: text)], "\(h.rows)")
            #expect(S.replies(h.store.tree).last?.errorMessage == text && S.replies(h.store.tree).last?.fd?.modelId == T.chat)

            try await Self.send("Again.", in: h)
            #expect(server.requests.count == before.count + 1)
            #expect(h.rows.suffix(2) == ["assistant Half an answer", "assistant " + ReplyErrorDocument.document(for: text)], "\(h.rows)")
            #expect(S.replies(h.store.tree).last?.errorMessage == text)
        }
    }

    @Test @MainActor
    func `an answer cut off before its end is kept and called a failure`() async throws {
        let server = SubscriptionServer([.events(Array(Events.text("Half an answer").dropLast()))])
        try await Self.run(server: server) { h in
            try await Self.send("Hi.", in: h)
            let text = try #require(SubscriptionError.temporarilyUnavailable(.chatGPT).errorDescription)
            #expect(h.rows == ["user Hi.", "assistant Half an answer", "assistant " + ReplyErrorDocument.document(for: text)], "\(h.rows)")
            #expect(server.requests.count == 1)
        }
    }

    @Test(arguments: [true, false]) @MainActor
    func `without a sign-in no request goes out and the message says where to go`(isKnown: Bool) async throws {
        let problem = SubscriptionError.signInRequired(.chatGPT), server = SubscriptionServer()
        try await Self.run(tokens: isKnown ? FakeSubscriptionTokens() : nil, server: server, problem: isKnown ? problem : nil) { h in
            try await Self.send("Hi.", in: h)
            #expect(server.requests.isEmpty)
            #expect(h.rows == ["user Hi.", "assistant " + ReplyErrorDocument.document(for: try #require(problem.errorDescription))], "\(h.rows)")
        }
    }
}
