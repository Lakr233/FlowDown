@testable import ChatClientKit
@preconcurrency @testable import FlowDown
import Foundation
import KWWKAI
@testable import Storage
import Testing

/// Requests of somebody who signed in to ChatGPT the way Codex does: aligned with Codex CLI (`codex_cli_rs`) and `kwwk`.
/// The tokens come from the app's own sessions, which renew them.
@Suite(.serialized, .globalAppState)
struct ChatGPTCodexTests {
    typealias S = FDConvSessionTests
    typealias T = SubscriptionTest
    typealias Chat = SubscriptionRequestChatTests
    typealias Events = SubscriptionEvents
    typealias Call = KWWKToolBridgeTests.Call

    /// A device where somebody is signed in.
    struct Desk {
        let openAI = ChatGPTTestServer()
        let store = SubscriptionCredentialMemoryStore()
        let sessions: SubscriptionSessions

        init(_ credential: (ChatGPTTestServer) -> SubscriptionCredential = { $0.codexCredential() }) throws {
            sessions = SubscriptionSessions(
                store: store, client: openAI.client, kwwkHTTPClient: openAI.kwwkClient, kwwkRefreshHTTPClient: openAI.kwwkClient,
                revocationPauses: [],
            )
            try sessions.adopt(credential(openAI), for: T.accountID)
        }

        func access() throws -> String { try #require(try store.credential(for: T.accountID)?.tokens?.access) }
    }

    static func expectAccepted(_ request: SubscriptionServer.Request, token: String, sourceLocation: SourceLocation = #_sourceLocation) {
        let headers = Dictionary(request.headers.map { ($0.key.lowercased(), $0.value) }) { $1 }, body = request.body
        #expect(request.url.absoluteString == "https://chatgpt.com/backend-api/codex/responses" && request.method == "POST", sourceLocation: sourceLocation)
        #expect(headers["authorization"] == "Bearer \(token)" && headers["chatgpt-account-id"] == "workspace-1", sourceLocation: sourceLocation)
        // Aligned with Codex CLI (`codex_cli_rs`), not FlowDown app identity.
        #expect(headers["user-agent"] == ChatGPTHTTPClient.userAgent && headers["originator"] == ChatGPTHTTPClient.originator, "\(headers.keys)", sourceLocation: sourceLocation)
        #expect(headers["user-agent"] == "codex_cli_rs" && headers["originator"] == "codex_cli_rs", sourceLocation: sourceLocation)
        #expect(headers["openai-beta"]?.isEmpty == false, sourceLocation: sourceLocation)
        #expect(body["model"] as? String == "gpt-6.1-sol" && body["store"] as? Bool == false && body["stream"] as? Bool == true, sourceLocation: sourceLocation)
        for refused in ["max_output_tokens", "temperature", "top_p", "metadata"] { #expect(body[refused] == nil, "\(refused)", sourceLocation: sourceLocation) }
        #expect(!request.input.isEmpty && request.input.allSatisfy { $0["role"] as? String != "system" }, sourceLocation: sourceLocation)
    }

    static func call(_ call: Call) -> [String: Any] { Events.callItem(call).filter { $0.key != "namespace" } }

    static func functions(_ request: SubscriptionServer.Request) -> [String] {
        (request.body["tools"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }.sorted()
    }

    // MARK: Conversations

    @Test @MainActor
    func `a conversation: the system prompt, a picture and a file`() async throws {
        let desk = try Desk(), server = SubscriptionServer([.events(Events.text("Hello!")), .events(Events.text("A square.")), .events(Events.text("Notes."))])
        try await Chat.run(tokens: desk.sessions, server: server) { h in
            try await Chat.send("Hi there.", in: h)
            try await Chat.send("What is this?", in: h, attachments: [ConvTest.imageAttachment()])
            try await Chat.send("And this?", in: h, attachments: [ConvTest.textAttachment()])
            #expect(h.records.filter { $0.hasPrefix("assistant") } == ["assistant stop Hello!", "assistant stop A square.", "assistant stop Notes."], "\(h.records)")
            let requests = server.requests
            try #require(requests.count == 3)
            for request in requests {
                Self.expectAccepted(request, token: try desk.access())
                #expect(request.input.first?["role"] as? String == "developer" && request.body["tools"] == nil)
            }
            let parts = requests[1].input.flatMap { $0["content"] as? [[String: Any]] ?? [] }
            #expect((parts.first { $0["type"] as? String == "input_image" }?["image_url"] as? String)?.hasPrefix("data:image/") == true)
            #expect(requests[2].input.suffix(2).flatMap(T.texts).contains { $0.contains("notes") }, "\(requests[2].input.suffix(2))")
            #expect(desk.openAI.read { $0.tokenRequests.isEmpty })
        }
    }

    @Test @MainActor
    func `a round of tools: the calls run, and go back with their results and the model's own reasoning`() async throws {
        let calls = [Call("call_a", "lookup", #"{"query":"weather"}"#), Call("call_b", "private_notes")]
        let desk = try Desk(), server = SubscriptionServer([
            .events(Events.reply([Events.reasoningItem(0, sealed: "SEALED")] + calls.map(Self.call))), .events(Events.text("Sunny.")),
        ])
        try await Chat.run(tools: [PromptCacheTools.lookup, PromptCacheTools.privateNotes], tokens: desk.sessions, server: server) { h in
            try await Chat.send("What is the weather?", in: h, tools: true)
            #expect(h.records == [
                "user What is the weather?", "system", "assistant toolUse thinking[Thinking 0.]  calls call_a,call_b", "toolResult call_a Result for weather.",
                "toolResult call_b Secret notes.", "assistant stop Sunny.",
            ], "\(h.records)")
            let requests = server.requests
            try #require(requests.count == 2)
            for request in requests {
                Self.expectAccepted(request, token: try desk.access())
                #expect(Self.functions(request) == ["lookup", "private_notes"], "\(request.body["tools"] ?? "none")")
            }
            let second = requests[1].input
            #expect(second.compactMap { $0["type"] as? String }.filter { $0 != "message" } == ["reasoning", "function_call", "function_call", "function_call_output", "function_call_output"], "\(second)")
            #expect(second.first { $0["type"] as? String == "reasoning" }?["encrypted_content"] as? String == "SEALED")
            #expect(second.filter { $0["type"] as? String == "function_call_output" }.map { $0["output"] as? String } == ["Result for weather.", "Secret notes."])
        }
    }

    @Test @MainActor
    func `stopping keeps what arrived`() async throws {
        let desk = try Desk(), begun = Array(Events.text("Hello").dropLast(3)), server = SubscriptionServer([.hanging(begun)])
        try await Chat.run(tokens: desk.sessions, server: server) { h in
            let sending = Task { try await Chat.send("Hi.", in: h) }
            try await ConvTest.waitUntil(timeout: .seconds(30)) { h.session.messages.contains { $0.role == .assistant && $0.document == "Hello" } }
            h.session.cancelCurrentTask {}
            try await sending.value
            #expect(h.records.contains("assistant aborted Hello"), "\(h.records)")
            #expect(server.requests.count == 1)
        }
    }

    // MARK: Tokens

    @Test @MainActor
    func `a refused token is renewed once, and a second refusal asks to sign in`() async throws {
        let desk = try Desk(), first = try desk.access()
        let server = SubscriptionServer([.status(401, #"{"detail":"Unauthorized"}"#), .events(Events.text("Hello!")), .status(401, ""), .status(401, "")])
        try await Chat.run(tokens: desk.sessions, server: server) { h in
            try await Chat.send("Hi.", in: h)
            #expect(h.rows == ["user Hi.", "assistant Hello!"], "\(h.rows)")
            let second = try desk.access(), requests = server.requests
            #expect(first != second && requests.map(\.authorization) == [["Bearer \(first)"], ["Bearer \(second)"]])
            for (request, token) in zip(requests, [first, second]) { Self.expectAccepted(request, token: token) }
            let (renewals, headers) = desk.openAI.read { ($0.tokenRequests, $0.tokenHeaders) }
            #expect(renewals.map { $0["grant_type"] } == ["refresh_token"] && renewals.first?["client_id"] == "app_EMoamEEZ73f0CkXaXp7hrann")
            #expect(headers.first?["User-Agent"] == ChatGPTHTTPClient.userAgent && headers.first?["originator"] == ChatGPTHTTPClient.originator)

            try await Chat.send("Again.", in: h)
            #expect(server.requests.count == 4 && desk.openAI.read { $0.tokenRequests.count } == 2)
            #expect(h.rows.last == "assistant " + ReplyErrorDocument.document(for: try #require(SubscriptionError.signInExpired(.chatGPT).errorDescription)), "\(h.rows)")
        }
    }

    @Test @MainActor
    func `a token that ran out is renewed before the request, and a used up renewal ends the sign-in`() async throws {
        let desk = try Desk { $0.codexCredential(expiresIn: -1) }, old = try desk.access(), server = SubscriptionServer([.events(Events.text("Hello!"))])
        try await Chat.run(tokens: desk.sessions, server: server) { h in
            try await Chat.send("Hi.", in: h)
            let new = try desk.access()
            #expect(server.requests.count == 1 && old != new)
            Self.expectAccepted(server.requests[0], token: new)
        }

        let ended = try Desk { $0.codexCredential(expiresIn: -1) }, silent = SubscriptionServer()
        ended.openAI.update { $0.tokenTrouble = [.nestedRefusal(status: 401, code: "refresh_token_reused")] }
        try await Chat.run(tokens: ended.sessions, server: silent) { h in
            try await Chat.send("Hi.", in: h)
            #expect(silent.requests.isEmpty && ended.sessions.state(for: T.accountID) == .expired)
            #expect(h.rows.last == "assistant " + ReplyErrorDocument.document(for: try #require(SubscriptionError.signInExpired(.chatGPT).errorDescription)), "\(h.rows)")
        }
    }

    /// Nobody has to sign in again because of an update.
    @Test @MainActor
    func `a former sign-in keeps chatting and renewing the way it did`() async throws {
        let desk = try Desk { $0.formerCredential(expiresIn: -1) }, server = SubscriptionServer([.events(Events.text("Hello!"))])
        try await Chat.run(tokens: desk.sessions, server: server) { h in
            try await Chat.send("Hi.", in: h)
            #expect(h.rows == ["user Hi.", "assistant Hello!"], "\(h.rows)")
            try #require(server.requests.count == 1)
            T.expectAccepted(server.requests[0], token: try desk.access())
            #expect(desk.openAI.read { $0.tokenRequests }.map { $0["client_id"] } == ["oaiapp_1"])
            #expect(desk.sessions.isFormerChatGPTSignIn(for: T.accountID))
        }
    }

    /// The list may have models of another device's new sign-in, which the former one is not for.
    @Test(arguments: [
        (400, #"{"error":{"message":"The requested model does not exist.","type":"invalid_request_error","param":"model","code":"model_not_found"}}"#),
        (400, #"{"error":{"message":"Not for this app.","type":"invalid_request_error","param":"model","code":null}}"#), (404, ""),
    ]) @MainActor
    func `a former sign-in whose model is refused offers to sign in again and stays`(status: Int, body: String) async throws {
        let desk = try Desk { $0.formerCredential() }, server = SubscriptionServer([.status(status, body), .events(Events.text("Hello!"))])
        try await Chat.run(tokens: desk.sessions, server: server) { h in
            try await Chat.send("Hi.", in: h)
            #expect(server.requests.count == 1 && desk.openAI.read { $0.tokenRequests.isEmpty })
            #expect(S.replies(h.store.tree).last?.errorMessage == SubscriptionError.signInExpired(.chatGPT).errorDescription)
            let code = try #require(S.replies(h.store.tree).last?.rawStopReason)
            let notice = try #require(SubscriptionNotice(code: code, modelID: T.chat))
            #expect(notice.reason == .signInExpired && notice.provider == .chatGPT && notice.accountID == T.accountID)
            #expect(notice.action.title == String(localized: "Sign In"))

            #expect(desk.sessions.state(for: T.accountID) == .signedIn)
            try await Chat.send("Again.", in: h)
            #expect(h.rows.last == "assistant Hello!", "\(h.rows)")
        }
    }

    // MARK: Refusals

    private static let refusals: [(SubscriptionServer.Answer, SubscriptionError)] = [
        (.status(429, #"{"error":{"type":"usage_limit_reached","message":"The usage limit has been reached","plan_type":"plus","resets_in_seconds":100}}"#), .usageLimitReached(.chatGPT)),
        (.status(503, #"{"error":{"code":"server_is_overloaded","message":"Busy."}}"#), .temporarilyUnavailable(.chatGPT)),
        (.status(502, "<html>Bad gateway</html>"), .temporarilyUnavailable(.chatGPT)),
        (.status(400, #"{"detail":"This model is not supported."}"#), .requestRefused("This model is not supported.")),
        (.status(403, "<html>Just a moment...</html>"), .requestRefused("HTTP 403")),
        (.events(SubscriptionEvents.failed(code: "server_is_overloaded")), .temporarilyUnavailable(.chatGPT)),
        (.events(SubscriptionEvents.failed(code: "slow_down")), .temporarilyUnavailable(.chatGPT)),
    ]

    @Test(arguments: refusals.indices) @MainActor
    func `a refusal is said once, in FlowDown's words where it has some`(_ index: Int) async throws {
        let (answer, error) = Self.refusals[index]
        let desk = try Desk(), server = SubscriptionServer([answer])
        try await Chat.run(tokens: desk.sessions, server: server) { h in
            try await Chat.send("Hi.", in: h)
            #expect(server.requests.count == 1, "nothing is asked again")
            #expect(h.rows == ["user Hi.", "assistant " + ReplyErrorDocument.document(for: try #require(error.errorDescription))], "\(h.rows)")
            #expect(desk.sessions.state(for: T.accountID) == .signedIn)
        }
    }

    // MARK: Without a Conversation

    private static func ask(_ desk: Desk, _ server: SubscriptionServer, _ context: Context, _ options: StreamOptions) async -> AssistantMessage {
        let model = KWWKSubscriptionCatalog.kwwkModel(identifier: "gpt-6.1-sol", provider: .chatGPT, region: nil, providerScope: "fd.codex.test")
        let provider = KWWKSubscriptionAPIProvider(
            api: model.api, accountID: T.accountID, provider: .chatGPT, region: nil, sessionID: nil, tokens: desk.sessions, httpClient: server,
        )
        return await provider.stream(model: model, context: context, options: options).result()
    }

    @Test
    func `the thinking level goes out as it is chosen`() async throws {
        let context = Context(systemPrompt: "Be brief.", messages: [.user(UserMessage(text: "Hi."))], tools: [])
        for (level, effort) in [(nil, nil), (.low, "low"), (.medium, "medium"), (.high, "high")] as [(ReasoningLevel?, String?)] {
            let desk = try Desk(), server = SubscriptionServer()
            var options = StreamOptions()
            options.reasoning = level
            options.maxTokens = 100
            options.temperature = 0.5
            _ = await Self.ask(desk, server, context, options)
            let request = try #require(server.requests.first)
            Self.expectAccepted(request, token: try desk.access())
            #expect((request.body["reasoning"] as? [String: Any])?["effort"] as? String == effort, "\(request.body["reasoning"] ?? "none")")
        }
    }

    /// What starts a compaction, and the request that makes the summary.
    @Test
    func `a conversation that is too long is recognized, and is summarized without tools`() async throws {
        let desk = try Desk(), server = SubscriptionServer([
            .status(400, #"{"error":{"message":"Your input exceeds the context window of this model.","code":"context_length_exceeded"}}"#), .events(Events.text("Recap.")),
        ])
        let context = Context(systemPrompt: "Summarize", messages: [.user(UserMessage(text: "Records"))], tools: [])
        let options = StreamOptions(toolChoice: .none, parallelToolCalls: false)
        #expect(await Self.ask(desk, server, context, options).failure?.category == .contextOverflow)
        #expect(await Self.ask(desk, server, context, options).stopReason == .stop)
        for request in server.requests {
            Self.expectAccepted(request, token: try desk.access())
            #expect(request.body["tools"] == nil && request.body["tool_choice"] == nil && request.body["parallel_tool_calls"] == nil)
        }
    }

    /// Shortcuts, titles and everything else that asks without a conversation.
    @Test @MainActor
    func `a request from Shortcuts goes the same way`() async throws {
        let desk = try Desk(), server = SubscriptionServer([.events(Events.reply([Self.call(Call("call_a", "lookup", #"{"query":"a"}"#))]))])
        try await T.with(tokens: desk.sessions, server: server) { manager in
            let response = try await manager.infer(
                with: T.chat, maxCompletionTokens: 64, input: [.system(content: .text("Be brief.")), .user(content: .text("Hi."))],
                tools: [PromptCacheTools.lookup.definition],
            )
            #expect(response.tools.map(\.name) == ["lookup"] && response.tools.map(\.args) == [#"{"query":"a"}"#], "\(response.tools)")
            let request = try #require(server.requests.first)
            Self.expectAccepted(request, token: try desk.access())
            #expect(request.input.map { $0["role"] as? String } == ["developer", "user"] && Self.functions(request) == ["lookup"])
            #expect(request.input.first.map { "\($0)" }?.contains("Be brief.") == true, "\(request.input)")
        }
    }

    @Test @MainActor
    func `the translation extension goes the same way`() async throws {
        let arguments = #"{"segments":[{"input":"Hello","translated":"Hallo"}]}"#
        let desk = try Desk(), server = SubscriptionServer([
            .events(Events.reply([Self.call(Call("call_a", TranslationProviderModel.outputTranslationToolName, arguments))])),
        ])
        let option = TranslationModelOption.subscription(TranslationSubscriptionModel(
            id: T.chat, accountID: T.accountID, provider: .chatGPT, hostLabel: "ChatGPT", modelIdentifier: "gpt-6.1-sol", displayName: "GPT-6.1 Sol",
            endpoint: SubscriptionProvider.chatGPT.endpoint(for: nil, account: nil), responseFormat: SubscriptionProvider.chatGPT.defaultResponseFormat,
            region: nil, capabilities: [.tool, .developerRole], mandatoryReasoning: false,
        ))
        let translation = TranslationProviderModel(subscriptionTokens: desk.sessions, httpClient: server, structuredTranslationProvider: { true })
        translation.translate(inputText: "Hello", model: option, language: "German", structured: true)
        await translation.waitForCurrentTranslation()
        #expect(translation.translationError == nil && translation.translationSegmentedResult.map(\.translated) == ["Hallo"])
        let request = try #require(server.requests.first)
        Self.expectAccepted(request, token: try desk.access())
        #expect(server.requests.count == 1 && Self.functions(request) == [TranslationProviderModel.outputTranslationToolName])
    }

    // MARK: Signing Out

    @Test
    func `signing out ends the sign-in as Codex does and says nothing when OpenAI does not answer`() async throws {
        let desk = try Desk(), refresh = try #require(try desk.store.credential(for: T.accountID)?.tokens?.refresh)
        #expect(await desk.sessions.signOut(T.accountID))
        let (sent, headers) = desk.openAI.read { ($0.revocations, $0.revocationHeaders) }
        #expect(sent == [["token": refresh, "token_type_hint": "refresh_token", "client_id": "app_EMoamEEZ73f0CkXaXp7hrann"]])
        #expect(headers.first?["Content-Type"] == "application/json" && headers.first?["User-Agent"] == ChatGPTHTTPClient.userAgent, "\(headers)")
        #expect(headers.first?["originator"] == ChatGPTHTTPClient.originator, "\(headers)")
        #expect(try desk.store.accountIDs().isEmpty)

        let offline = try Desk()
        offline.openAI.update { $0.revokeTrouble = [.network(.notConnectedToInternet)] }
        #expect(await offline.sessions.signOut(T.accountID), "Codex says nothing about it either")
        #expect(try offline.store.accountIDs().isEmpty)
    }

    /// Tokens never lie in the open: not in what is kept of an account, and not in what an older version reads.
    @Test
    func `an older version finds the tokens where it looks for them`() throws {
        let credential = ChatGPTTestServer().codexCredential()
        let object = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(credential)) as? [String: Any])
        #expect(object["clientID"] is String && object["subject"] as? String == "workspace-1:user-1" && object["savedAt"] != nil)
        let tokens = try #require(object["tokens"] as? [String: Any])
        #expect(tokens["access"] as? String == credential.tokens?.access && tokens["refresh"] as? String == credential.tokens?.refresh)
    }
}
