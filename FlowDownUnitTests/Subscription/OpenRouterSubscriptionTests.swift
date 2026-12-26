@testable import ChatClientKit
@preconcurrency @testable import FlowDown
import Foundation
import KWWKAI
import os
@testable import Storage
import Testing

/// OpenRouter PKCE sign-in, `/api/v1/key`, on-demand 400-model catalog, Chat Completions SSE, headers, and error mapping.
@Suite(.serialized, .globalAppState)
struct OpenRouterSubscriptionTests {
    typealias S = FDConvSessionTests
    typealias T = SubscriptionTest
    typealias Chat = SubscriptionRequestChatTests

    // MARK: Fake OpenRouter Server

    final class FakeOpenRouterServer: @unchecked Sendable {
        struct State {
            var exchangeBodies: [[String: Any]] = []
            var keyHeaders: [[String: String]] = []
            var userModelRequests = 0
            var publicModelRequests = 0
            var requestedPaths: [String] = []
            var nextKey = "sk-or-v1-test-key-1"
            var keyLabel: String? = "sk-or-v1-au7...890"
            var keyStatus = 200
            var userModelsStatus = 200
            var userModelsPayload: [String: Any] = ["data": []]
            var publicModelsStatus = 200
            var publicModelsPayload: [String: Any] = ["data": []]
            var exchangeStatus = 200
        }

        let host = "openrouter-\(UUID().uuidString.prefix(8).lowercased()).example.com"
        let state = OSAllocatedUnfairLock(uncheckedState: State())

        init() { OpenRouterStubProtocol.setServer(self, host: host) }

        func update(_ change: (inout State) -> Void) { state.withLockUnchecked { change(&$0) } }
        func read<Value>(_ body: (State) -> Value) -> Value { state.withLockUnchecked { body($0) } }

        var client: OpenRouterSubscriptionClient {
            let endpoints = OpenRouterSubscriptionClient.Endpoints(
                authorize: url("auth"),
                exchangeKey: url("api/v1/auth/keys"),
                keyInfo: url("api/v1/key"),
                userModels: url("api/v1/models/user"),
                publicModels: url("api/v1/models"),
            )
            return OpenRouterSubscriptionClient(endpoints: endpoints) { $0.protocolClasses = [OpenRouterStubProtocol.self] }
        }

        func allow(_ page: URL, code: String = "or-code-1") -> URL {
            let query = ChatGPTTestServer.query(page)
            let callback = query["callback_url"]!
            let stateValue = query["state"]!
            return URL(string: "\(callback)?code=\(code)&state=\(stateValue)")!
        }

        func deny(_ page: URL, includeState: Bool) -> URL {
            let query = ChatGPTTestServer.query(page)
            let callback = query["callback_url"]!
            if includeState, let stateValue = query["state"] {
                return URL(string: "\(callback)?error=access_denied&state=\(stateValue)")!
            }
            return URL(string: "\(callback)?error=access_denied")!
        }

        private func url(_ path: String) -> URL { URL(string: "https://\(host)/\(path)")! }

        fileprivate func reply(to request: URLRequest, body: Data) -> (Int, Data) {
            state.withLockUnchecked { state in
                let path = request.url?.path ?? ""
                state.requestedPaths.append(path)
                switch path {
                case "/api/v1/auth/keys":
                    if let obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] {
                        state.exchangeBodies.append(obj)
                    }
                    guard state.exchangeStatus == 200 else {
                        return (state.exchangeStatus, Self.json(["error": ["code": "invalid_code", "message": "Invalid code"]]))
                    }
                    return (200, Self.json(["key": state.nextKey, "user_id": "usr_1"]))
                case "/api/v1/key":
                    state.keyHeaders.append(request.allHTTPHeaderFields ?? [:])
                    guard state.keyStatus == 200 else {
                        return (state.keyStatus, Self.json(["error": ["message": "Unauthorized"]]))
                    }
                    var data: [String: Any] = ["is_free_tier": false]
                    if let label = state.keyLabel { data["label"] = label }
                    return (200, Self.json(["data": data]))
                case "/api/v1/models/user":
                    state.userModelRequests += 1
                    guard state.userModelsStatus == 200 else {
                        return (state.userModelsStatus, Self.json(["error": ["message": "Failed"]]))
                    }
                    return (200, Self.json(state.userModelsPayload))
                case "/api/v1/models":
                    state.publicModelRequests += 1
                    guard state.publicModelsStatus == 200 else {
                        return (state.publicModelsStatus, Self.json(["error": ["message": "Failed"]]))
                    }
                    return (200, Self.json(state.publicModelsPayload))
                default:
                    return (404, Self.json(["error": ["message": "Not Found"]]))
                }
            }
        }

        private static func json(_ object: [String: Any]) -> Data {
            try! JSONSerialization.data(withJSONObject: object)
        }
    }

    final class OpenRouterStubProtocol: URLProtocol {
        private static let servers = OSAllocatedUnfairLock(uncheckedState: [String: FakeOpenRouterServer]())

        static func setServer(_ server: FakeOpenRouterServer, host: String) {
            servers.withLockUnchecked { $0[host] = server }
        }

        override class func canInit(with _: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}

        override func startLoading() {
            guard let url = request.url, let server = Self.servers.withLockUnchecked({ $0[url.host ?? ""] }) else {
                client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
                return
            }
            let (status, body) = server.reply(to: request, body: readBody())
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        }

        private func readBody() -> Data {
            guard let stream = request.httpBodyStream else { return request.httpBody ?? Data() }
            stream.open()
            defer { stream.close() }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                data.append(buffer, count: count)
            }
            return data
        }
    }

    private static func makeCatalogEntries(count: Int) -> [[String: Any]] {
        (0 ..< count).map { index in
            [
                "id": "vendor/model-\(index)",
                "name": "Vendor: Model \(index)",
                "context_length": 262_144,
                "architecture": [
                    "input_modalities": index == 0 ? ["text", "image"] : ["text"],
                    "output_modalities": ["text"],
                ],
                "supported_parameters": index % 2 == 0 ? ["tools", "reasoning"] : ["temperature"],
                "reasoning": ["mandatory": index == 0],
            ] as [String: Any]
        }
    }

    private static func chatChunk(_ content: String? = nil, finishReason: String? = nil, usage: [String: Any]? = nil) -> String {
        var delta: [String: Any] = [:]
        if let content { delta["content"] = content }
        var choice: [String: Any] = ["index": 0, "delta": delta]
        choice["finish_reason"] = finishReason ?? NSNull()
        var root: [String: Any] = ["id": "gen-1", "object": "chat.completion.chunk", "choices": [choice]]
        if let usage { root["usage"] = usage }
        let data = try! JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
        return "data: \(String(decoding: data, as: UTF8.self))\n\n"
    }

    // MARK: PKCE, Profile & Large Catalog

    @Test(.timeLimit(.minutes(1))) @MainActor
    func `PKCE sign-in verifies state, calls api v1 key, saves zero models for 400-model catalog, and toggles one model`() async throws {
        try await SyncedDevice.with("openrouter-pkce") { device in
            SyncSettings.setSyncEnabled(false)
            let erase = SubscriptionAccountStore.eraseCredentials
            let (defaults, suite) = try StorageUnitTestSupport.makeDefaults("OpenRouterSignIns")
            defer {
                SubscriptionAccountStore.eraseCredentials = erase
                defaults.removePersistentDomain(forName: suite)
            }
            try await T.with(accounts: []) { manager in
                ModelManager.ModelIdentifier.defaultModelForConversation = ""
                let server = FakeOpenRouterServer()
                let entries = Self.makeCatalogEntries(count: 400) + [
                    [
                        "id": "vendor/image-only",
                        "name": "Image Only",
                        "architecture": ["input_modalities": ["text"], "output_modalities": ["image"]],
                    ],
                ]
                server.update { $0.userModelsPayload = ["data": entries] }

                let credentials = SubscriptionCredentialMemoryStore()
                let forgedStatuses = OSAllocatedUnfairLock<[Int]>(initialState: [])
                let browser = ChatGPTTestBrowser { page in
                    let callback = ChatGPTTestServer.query(page)["callback_url"]!
                    for bad in ["?code=evil&state=wrong", "?code=evil"] {
                        let status = try await ChatGPTTestBrowser.visit(URL(string: callback + bad)!).status
                        forgedStatuses.withLock { $0.append(status) }
                    }
                    try await ChatGPTTestBrowser.visit(server.allow(page))
                }
                let sessions = SubscriptionSessions(store: credentials, openRouterClient: server.client)
                let signIn = SubscriptionSignIn(sessions: sessions, presenter: browser, timeLimit: .seconds(30), notifications: NotificationCenter())
                let source = SubscriptionAccountSource(sessions: sessions, signIn: signIn, defaults: defaults)
                source.connect(to: manager)
                _ = try await device.launch()

                let result = try await source.signIn(to: .openRouter)
                #expect(forgedStatuses.withLock { $0 } == [400, 400])

                let authPage = try #require(browser.pages.first)
                let authQuery = ChatGPTTestServer.query(authPage)
                #expect(authQuery["code_challenge_method"] == "S256")
                #expect(authQuery["key_label"] == "FlowDown")
                #expect(authQuery["callback_url"]?.hasPrefix("http://127.0.0.1:") == true)
                #expect(authQuery["callback_url"]?.hasSuffix("/callback") == true)

                let exchange = try #require(server.read { $0.exchangeBodies.first })
                #expect(exchange["code"] as? String == "or-code-1")
                #expect(exchange["code_challenge_method"] as? String == "S256")
                #expect((exchange["code_verifier"] as? String)?.isEmpty == false)

                let paths = server.read { $0.requestedPaths }
                #expect(paths.contains("/api/v1/key"))
                #expect(!paths.contains("/api/v1/auth/key"))
                #expect(!paths.contains("/api/v1/credits"))

                let expectedHash = SubscriptionIdentity.sha256Hex("sk-or-v1-test-key-1")
                let file = try #require(SubscriptionAccountStore.shared.account(id: result.accountID))
                #expect(file.provider == SubscriptionProvider.openRouter.rawValue)
                #expect(file.account.subject == expectedHash)
                #expect(file.account.keyHash == expectedHash)
                #expect(file.account.email == "sk-or-v1-au7...890")
                #expect(file.models.isEmpty, "0 models written to .fdmm on sign-in")
                #expect(ModelManager.ModelIdentifier.defaultModelForConversation.isEmpty)
                #expect(source.account(result.accountID)?.usageURL.absoluteString == "https://openrouter.ai/keys/\(expectedHash)")

                // refreshModels must NOT write 400 models into .fdmm.
                try await source.refreshModels(of: result.accountID)
                #expect(SubscriptionAccountStore.shared.account(id: result.accountID)?.models.isEmpty == true)

                // On-demand catalog fetch filters out image-only output models and caches in memory.
                let catalog = try await source.fetchOpenRouterCatalog(accountID: result.accountID)
                #expect(catalog.count == 400)
                #expect(catalog.allSatisfy { !$0.isEnabled })
                #expect(catalog[0].capabilities == [.visual, .tool])
                #expect(catalog[0].mandatoryReasoning == true)
                #expect(server.read { $0.userModelRequests } == 1)

                // Cached read does not hit network again.
                _ = try await source.fetchCatalog(for: result.accountID)
                #expect(server.read { $0.userModelRequests } == 1)

                // Turning on 1 model saves only 1 model in .fdmm and sets it as the default model.
                source.setOpenRouterModel(catalog[0], isOn: true, accountID: result.accountID)
                let updated = try #require(SubscriptionAccountStore.shared.account(id: result.accountID))
                #expect(updated.models.count == 1)
                #expect(updated.models[0].identifier == "vendor/model-0")
                #expect(updated.models[0].mandatoryReasoning == true)
                let expectedModelID = SubscriptionModelID(accountID: result.accountID, modelIdentifier: "vendor/model-0").id
                #expect(ModelManager.ModelIdentifier.defaultModelForConversation == expectedModelID)

                // Turning off the last enabled model clears defaultModelForConversation immediately;
                // enabling a new model B then promotes B to default and keeps it after checkDefaultModels().
                source.setOpenRouterModel(catalog[0], isOn: false, accountID: result.accountID)
                #expect(SubscriptionAccountStore.shared.account(id: result.accountID)?.models.isEmpty == true)
                #expect(ModelManager.ModelIdentifier.defaultModelForConversation.isEmpty)
                source.setOpenRouterModel(catalog[1], isOn: true, accountID: result.accountID)
                let secondModelID = SubscriptionModelID(accountID: result.accountID, modelIdentifier: "vendor/model-1").id
                #expect(ModelManager.ModelIdentifier.defaultModelForConversation == secondModelID)
                manager.checkDefaultModels()
                #expect(ModelManager.ModelIdentifier.defaultModelForConversation == secondModelID)
                source.setOpenRouterModel(catalog[1], isOn: false, accountID: result.accountID)
                #expect(SubscriptionAccountStore.shared.account(id: result.accountID)?.models.isEmpty == true)

                // Sign-out deletes local Keychain credential and returns true without remote revocation.
                #expect(await source.signOut(accountID: result.accountID) == true)
                #expect(try credentials.accountIDs().isEmpty)

                // Signed-out OpenRouter account must NEVER report ChatGPT sign-in errors.
                do {
                    _ = try await source.fetchOpenRouterCatalog(accountID: result.accountID, forceRefresh: true)
                    Issue.record("expected OpenRouter sign-in required")
                } catch let error as SubscriptionError {
                    #expect(error == .signInRequired(.openRouter))
                    #expect(error.localizedDescription.contains("OpenRouter"))
                    #expect(!error.localizedDescription.contains("ChatGPT"))
                }
                let racingClient = SubscriptionRequestClient(
                    accountID: result.accountID, provider: .openRouter, responseFormat: .chatCompletions,
                    tokens: sessions, inner: SubscriptionServer([]),
                )
                do {
                    _ = try await racingClient.stream(
                        url: URL(string: "https://openrouter.ai/api/v1/chat/completions")!,
                        method: "POST", headers: [:], body: Data(#"{"model":"vendor/model-0","messages":[]}"#.utf8), cancellation: nil,
                    )
                    Issue.record("expected OpenRouter sign-in required on request")
                } catch let failure as ProviderFailure {
                    #expect(failure.message == SubscriptionError.signInRequired(.openRouter).errorDescription)
                    #expect(!failure.message.contains("ChatGPT"))
                }
            }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func `PKCE cancel and deny with or without state are handled cleanly`() async throws {
        let server = FakeOpenRouterServer()
        let store = SubscriptionCredentialMemoryStore()
        let browser = ChatGPTTestBrowser { _ in throw SubscriptionError.cancelled }
        let sessions = SubscriptionSessions(store: store, openRouterClient: server.client)
        let signIn = SubscriptionSignIn(sessions: sessions, presenter: browser, timeLimit: .seconds(10), notifications: NotificationCenter())

        await #expect(throws: SubscriptionError.cancelled) {
            _ = try await signIn.signIn(to: .openRouter, .newAccount { _ in "ACC-1" })
        }

        for includeState in [true, false] {
            browser.use { page in try await ChatGPTTestBrowser.visit(server.deny(page, includeState: includeState)) }
            await #expect(throws: SubscriptionError.notAllowed(.openRouter)) {
                _ = try await signIn.signIn(to: .openRouter, .newAccount { _ in "ACC-1" })
            }
        }
        #expect(try store.accountIDs().isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func `catalog falls back to public models when user models fails or is empty, and label defaults to OpenRouter`() async throws {
        let server = FakeOpenRouterServer()
        server.update {
            $0.keyLabel = ""
            $0.userModelsStatus = 500
            $0.publicModelsPayload = ["data": Self.makeCatalogEntries(count: 2)]
        }
        let info = try await server.client.fetchKeyInfo(token: "sk-or-v1-test-key-2")
        #expect(info.label == "OpenRouter")
        #expect(info.keyHash == SubscriptionIdentity.sha256Hex("sk-or-v1-test-key-2"))

        let models = try await server.client.fetchCatalog(token: "sk-or-v1-test-key-2")
        #expect(models.count == 2)
        #expect(server.read { ($0.userModelRequests, $0.publicModelRequests) } == (1, 1))
    }

    // MARK: Chat Completions SSE, Headers, & Error Mapping

    @Test
    func `Chat Completions SSE handles processing comments, trailing usage chunk, stream error, finish_reason error, and truncation`() async throws {
        let url = URL(string: "https://openrouter.ai/api/v1/chat/completions")!
        let reqBody = Data(#"{"model":"vendor/model-0","messages":[{"role":"user","content":"Hi"}],"temperature":0.7,"stream":true}"#.utf8)

        // 1. Valid stream with `: OPENROUTER PROCESSING` comment + trailing usage frame repeating finish_reason + `[DONE]`.
        let validEvents = [
            ": OPENROUTER PROCESSING\n\n",
            Self.chatChunk("Hello"),
            Self.chatChunk(" world", finishReason: "stop"),
            Self.chatChunk(nil, finishReason: "stop", usage: ["prompt_tokens": 10, "completion_tokens": 5]),
            "data: [DONE]\n\n",
        ]
        let okServer = SubscriptionServer([.events(validEvents)])
        let okClient = SubscriptionRequestClient(
            accountID: "acc", provider: .openRouter, responseFormat: .chatCompletions,
            tokens: FakeSubscriptionTokens(), inner: okServer,
        )
        let (_, okStream) = try await okClient.stream(
            url: url, method: "POST",
            headers: ["HTTP-Referer": "https://kwwk.dev", "X-OpenRouter-Title": "kwwk", "X-OpenRouter-Categories": "cli-agent"],
            body: reqBody, cancellation: nil,
        )
        var parsed: [SSEMessage] = []
        for try await msg in parseSSE(bytes: okStream) { parsed.append(msg) }
        #expect(parsed.count == 4, "comment skipped, all 3 data chunks and [DONE] forwarded")
        #expect(parsed.last?.data == "[DONE]")
        let sent = try #require(okServer.requests.first)
        #expect(sent.headers["HTTP-Referer"] == "https://flowdown.ai")
        #expect(sent.headers["X-OpenRouter-Title"] == "FlowDown")
        #expect(sent.headers["X-OpenRouter-Categories"] == "general-chat,personal-agent")
        // Non-ChatGPT body must pass through without stripping temperature or messages.
        #expect(sent.body["temperature"] as? Double == 0.7)
        #expect(sent.body["messages"] != nil)

        // 2. HTTP 200 mid-stream error object with 402 credits limit.
        let errServer = SubscriptionServer([.events([
            Self.chatChunk("Partial"),
            "data: {\"error\":{\"code\":402,\"message\":\"Insufficient credits\",\"metadata\":{\"limit_source\":\"openrouter_credits\"}}}\n\n",
        ])])
        let errClient = SubscriptionRequestClient(
            accountID: "acc", provider: .openRouter, responseFormat: .chatCompletions,
            tokens: FakeSubscriptionTokens(), inner: errServer,
        )
        let (_, errStream) = try await errClient.stream(url: url, method: "POST", headers: [:], body: reqBody, cancellation: nil)
        do {
            for try await _ in parseSSE(bytes: errStream) {}
            Issue.record("expected stream error")
        } catch let failure as ProviderFailure {
            #expect(failure.message == SubscriptionError.balanceOrLimitReached(.openRouter).errorDescription)
            #expect(failure.providerCode == SubscriptionRequestFailure.code(of: SubscriptionError.balanceOrLimitReached(.openRouter)))
        }

        // 3. `choices[0].finish_reason == "error"` fails immediately.
        let finishErrServer = SubscriptionServer([.events([Self.chatChunk(nil, finishReason: "error")])])
        let finishErrClient = SubscriptionRequestClient(
            accountID: "acc", provider: .openRouter, responseFormat: .chatCompletions,
            tokens: FakeSubscriptionTokens(), inner: finishErrServer,
        )
        let (_, finishErrStream) = try await finishErrClient.stream(url: url, method: "POST", headers: [:], body: reqBody, cancellation: nil)
        do {
            for try await _ in parseSSE(bytes: finishErrStream) {}
            Issue.record("expected finish_reason error")
        } catch let failure as ProviderFailure {
            #expect(failure.message == SubscriptionError.temporarilyUnavailable(.openRouter).errorDescription)
        }

        // 4. Cut-off stream (no finish_reason, no [DONE]) fails.
        let cutServer = SubscriptionServer([.events([Self.chatChunk("Half")])])
        let cutClient = SubscriptionRequestClient(
            accountID: "acc", provider: .openRouter, responseFormat: .chatCompletions,
            tokens: FakeSubscriptionTokens(), inner: cutServer,
        )
        let (_, cutStream) = try await cutClient.stream(url: url, method: "POST", headers: [:], body: reqBody, cancellation: nil)
        do {
            for try await _ in parseSSE(bytes: cutStream) {}
            Issue.record("expected truncated stream failure")
        } catch let failure as ProviderFailure {
            #expect(failure.message == SubscriptionError.temporarilyUnavailable(.openRouter).errorDescription)
        }
    }

    @Test @MainActor
    func `OpenRouter attribution headers are sent on both main chat and auxiliary inference`() async throws {
        let accountID = "1A2B3C4D-5E6F-4789-ABCD-1234567890AB"
        let modelID = SubscriptionModelID(accountID: accountID, modelIdentifier: "vendor/model-0").id
        let account = ManagedModelFile(
            objectId: accountID,
            provider: SubscriptionProvider.openRouter.rawValue,
            account: .init(subject: "hash1", email: "key-1", clientID: "", keyHash: "hash1"),
            models: [.init(identifier: "vendor/model-0", name: "Model 0", capabilities: [.visual, .tool], contextLength: 200_000, isEnabled: true, mandatoryReasoning: true)],
        )
        let reply = [Self.chatChunk("Hello from OpenRouter", finishReason: "stop"), "data: [DONE]\n\n"]
        let server = SubscriptionServer([.events(reply), .events(reply)])
        try await T.with(accounts: [account], server: server) { manager in
            // 1. Auxiliary inference (ChatClientKit path).
            let response = try await manager.infer(with: modelID, input: [.user(content: .text("Hi"))])
            #expect(response.text == "Hello from OpenRouter")

            // 2. Main chat (KWWKModelRegistry / FDConvSession path).
            try await S.run(tools: [], dynamicInfo: false, script: S.Script([])) { h in
                h.session.models.chat = modelID
                h.engine.httpClient = server
                let finished = ConvTest.Flag()
                let queue = DataAreaQueue.conversation(h.conversation.id)
                h.session.doInfere(modelID: modelID, inputObject: .init(text: "Chat hi")) {
                    queue.enqueue { DispatchQueue.main.async { finished.value = true } }
                }
                try await ConvTest.waitUntil(timeout: .seconds(30)) { finished.value }
            }

            try #require(server.requests.count == 2)
            for request in server.requests {
                #expect(request.url.absoluteString == "https://openrouter.ai/api/v1/chat/completions")
                #expect(request.headers["HTTP-Referer"] == "https://flowdown.ai")
                #expect(request.headers["X-OpenRouter-Title"] == "FlowDown")
                #expect(request.headers["X-OpenRouter-Categories"] == "general-chat,personal-agent")
                #expect(request.body["reasoning"] == nil && request.body["reasoning_effort"] == nil)
            }
        }
    }

    @Test
    func `402 limit sources distinguish transient concurrency from depleted balance, and 401 expires permanent token without retry`() async throws {
        let inFlight = SubscriptionRequestFailure.error(
            status: 402,
            details: .init(["error": ["code": 402, "message": "Too many in-flight", "metadata": ["limit_source": "openrouter_in_flight_budget"]]]),
            provider: .openRouter,
        )
        #expect(inFlight == .temporarilyUnavailable(.openRouter))

        let credits = SubscriptionRequestFailure.error(
            status: 402,
            details: .init(["error": ["code": 402, "message": "No credits", "metadata": ["limit_source": "openrouter_credits"]]]),
            provider: .openRouter,
        )
        #expect(credits == .balanceOrLimitReached(.openRouter))

        let keyLimit = SubscriptionRequestFailure.error(
            status: 403,
            details: .init(["error": ["code": 403, "message": "Key limit", "metadata": ["limit_source": "openrouter_key_limit"]]]),
            provider: .openRouter,
        )
        #expect(keyLimit == .balanceOrLimitReached(.openRouter))

        let store = SubscriptionCredentialMemoryStore()
        let sessions = SubscriptionSessions(store: store)
        try sessions.adopt(.permanentToken("sk-or-v1-test-perm", provider: .openRouter, subject: "hash"), for: "or-acc")
        let server = SubscriptionServer([.status(401, #"{"error":{"message":"Invalid token"}}"#)])
        let client = SubscriptionRequestClient(
            accountID: "or-acc", provider: .openRouter, responseFormat: .chatCompletions,
            tokens: sessions, inner: server,
        )
        do {
            _ = try await client.stream(
                url: URL(string: "https://openrouter.ai/api/v1/chat/completions")!,
                method: "POST", headers: [:], body: Data(#"{"model":"m","messages":[]}"#.utf8), cancellation: nil,
            )
            Issue.record("expected 401 failure")
        } catch let failure as ProviderFailure {
            #expect(failure.message == SubscriptionError.signInExpired(.openRouter).errorDescription)
            #expect(failure.httpStatus == 401)
        }
        #expect(server.requests.count == 1, "permanent token must NOT send a duplicate retry request")
        #expect(sessions.state(for: "or-acc") == .expired)

        // OpenRouter reasoning_details JSON array is preserved across tool turns.
        let sealed = KWWKAI.ThinkingContent(
            thinking: "thought",
            thinkingSignature: #"[{"type":"reasoning.encrypted","id":"r1","data":"opaque"}]"#,
        )
        #expect(KWWKRequestPasses.isSealedReasoning(sealed))
    }
}
