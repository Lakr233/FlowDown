@testable import ChatClientKit
import Combine
@preconcurrency @testable import FlowDown
import Foundation
import KWWKAI
import os
@testable import Storage
import Testing

/// OpenCode Go 3-step verification, dual wire routing, `x-opencode-session` & `User-Agent` headers, and error/notice mapping.
@Suite(.serialized, .globalAppState)
struct OpenCodeGoSubscriptionTests {
    typealias S = FDConvSessionTests
    typealias T = SubscriptionTest

    final class FakeOpenCodeServer: @unchecked Sendable {
        struct Recorded {
            let path: String
            let headers: [String: String]
        }

        struct State {
            var requests: [Recorded] = []
            var meStatus = 200
            var mePayload: [String: Any] = ["workspace": ["id": "wrk_123", "name": "Studio Workspace"]]
            var usageStatus = 200
            var usagePayload: [String: Any] = ["plan": "go"]
            var modelsStatus = 200
            var modelsPayload: [String: Any] = ["data": []]
        }

        let host = "opencode-\(UUID().uuidString.prefix(8).lowercased()).example.com"
        let state = OSAllocatedUnfairLock(uncheckedState: State())

        init() { OpenCodeStubProtocol.setServer(self, host: host) }

        func update(_ change: (inout State) -> Void) { state.withLockUnchecked { change(&$0) } }
        func read<Value>(_ body: (State) -> Value) -> Value { state.withLockUnchecked { body($0) } }

        var client: OpenCodeGoSubscriptionClient {
            let endpoints = OpenCodeGoSubscriptionClient.Endpoints(
                me: url("console/api/v2/me"),
                usage: url("inference/go/v1/usage"),
                models: url("inference/go/v1/models"),
            )
            return OpenCodeGoSubscriptionClient(endpoints: endpoints) { $0.protocolClasses = [OpenCodeStubProtocol.self] }
        }

        private func url(_ path: String) -> URL { URL(string: "https://\(host)/\(path)")! }

        fileprivate func reply(to request: URLRequest) -> (Int, Data) {
            state.withLockUnchecked { state in
                let path = request.url?.path ?? ""
                state.requests.append(Recorded(path: path, headers: request.allHTTPHeaderFields ?? [:]))
                switch path {
                case "/console/api/v2/me":
                    return (state.meStatus, Self.json(state.mePayload))
                case "/inference/go/v1/usage":
                    return (state.usageStatus, Self.json(state.usagePayload))
                case "/inference/go/v1/models":
                    return (state.modelsStatus, Self.json(state.modelsPayload))
                default:
                    return (404, Self.json(["error": ["message": "Not Found"]]))
                }
            }
        }

        private static func json(_ object: [String: Any]) -> Data {
            try! JSONSerialization.data(withJSONObject: object)
        }
    }

    final class OpenCodeStubProtocol: URLProtocol {
        private static let servers = OSAllocatedUnfairLock(uncheckedState: [String: FakeOpenCodeServer]())

        static func setServer(_ server: FakeOpenCodeServer, host: String) {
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
            let (status, body) = server.reply(to: request)
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    private static func header(_ name: String, in headers: [String: String]) -> String? {
        headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    private static func chatChunk(_ text: String, finishReason: String? = nil) -> String {
        var choice: [String: Any] = ["index": 0, "delta": ["content": text]]
        choice["finish_reason"] = finishReason ?? NSNull()
        let data = try! JSONSerialization.data(withJSONObject: ["id": "oc-1", "choices": [choice]], options: [.sortedKeys])
        return "data: \(String(decoding: data, as: UTF8.self))\n\n"
    }

    // MARK: 3-Step Verification & Model Filtering

    @Test(.timeLimit(.minutes(1))) @MainActor
    func `3-step verification checks me, blocks 403 EntitlementError on usage, and filters chat, training, featured, and wireFormat`() async throws {
        try await SyncedDevice.with("opencode-verify") { device in
            SyncSettings.setSyncEnabled(false)
            let erase = SubscriptionAccountStore.eraseCredentials
            let (defaults, suite) = try StorageUnitTestSupport.makeDefaults("OpenCodeSignIns")
            defer {
                SubscriptionAccountStore.eraseCredentials = erase
                defaults.removePersistentDomain(forName: suite)
            }
            try await T.with(accounts: []) { manager in
                ModelManager.ModelIdentifier.defaultModelForConversation = ""
                let server = FakeOpenCodeServer()
                let credentials = SubscriptionCredentialMemoryStore()
                let sessions = SubscriptionSessions(store: credentials, openCodeGoClient: server.client)
                let signIn = SubscriptionSignIn(sessions: sessions, presenter: ChatGPTTestBrowser { _ in }, notifications: NotificationCenter())
                let source = SubscriptionAccountSource(sessions: sessions, signIn: signIn, defaults: defaults)
                source.connect(to: manager)
                _ = try await device.launch()

                // 1. 403 EntitlementError on /usage blocks saving .fdmm and Keychain.
                server.update {
                    $0.usageStatus = 403
                    $0.usagePayload = ["type": "EntitlementError", "message": "OpenCode Go subscription required."]
                }
                await #expect(throws: SubscriptionError.subscriptionUnavailable(.openCodeGo)) {
                    _ = try await source.connectToken(to: .openCodeGo, token: "oc_sk_no_sub")
                }
                #expect(try source.accounts.value.isEmpty && credentials.accountIDs().isEmpty)

                // 1b. Non-entitlement 403 (e.g. missing_scope) reports the actual refusal rather than subscriptionUnavailable.
                server.update {
                    $0.usageStatus = 403
                    $0.usagePayload = ["error": ["code": "missing_scope", "message": "Token lacks models scope."]]
                }
                await #expect(throws: SubscriptionError.requestRefused("Token lacks models scope.")) {
                    _ = try await source.connectToken(to: .openCodeGo, token: "oc_sk_bad_scope")
                }
                #expect(try source.accounts.value.isEmpty && credentials.accountIDs().isEmpty)

                // 2. Full 3-step success with mixed model types, training flag, featured flags, and dual recommended_api.
                server.update {
                    $0.requests = []
                    $0.usageStatus = 200
                    $0.usagePayload = ["plan": "go"]
                    $0.modelsPayload = ["data": [
                        [
                            "id": "gpt-6-luna", "name": "GPT-6 Luna", "type": "chat", "recommended_api": "responses",
                            "modalities": ["input": ["text", "image/jpeg", "image/png"], "output": ["text"]],
                            "capabilities": ["tools": ["supported": true]],
                            "limit": ["context": 1_050_000],
                            "go": ["featured": true, "training": false],
                        ],
                        [
                            "id": "claude-haiku-5-5", "name": "Claude Haiku 5.5", "type": "chat", "recommended_api": "messages",
                            "modalities": ["input": ["text", "image/webp"], "output": ["text"]],
                            "capabilities": ["tools": ["supported": true]],
                            "limit": ["context": 1_000_000],
                            "go": ["featured": true, "training": false],
                        ],
                        [
                            "id": "deepseek-v4-pro", "name": "DeepSeek V4 Pro", "type": "chat", "recommended_api": "chat-completions",
                            "modalities": ["input": ["text"], "output": ["text"]],
                            "capabilities": ["tools": ["supported": true]],
                            "api": ["chat-completions": ["compatibility": ["reasoning_field": "reasoning_content"]]],
                            "limit": ["context": 1_000_000],
                            "go": ["featured": false, "training": false],
                        ],
                        [
                            "id": "iceman-contributor-free", "name": "Free Training", "type": "chat", "recommended_api": "chat-completions",
                            "go": ["featured": true, "training": true],
                        ],
                        [
                            "id": "embed-1", "name": "Embedding Model", "type": "embedding", "recommended_api": "embeddings",
                            "go": ["featured": false, "training": false],
                        ],
                    ]]
                }
                let result = try await source.connectToken(to: .openCodeGo, token: "oc_sk_valid_1")
                let recorded = server.read { $0.requests }
                #expect(recorded.map(\.path) == ["/console/api/v2/me", "/inference/go/v1/usage", "/inference/go/v1/models"])
                for req in recorded {
                    #expect(Self.header("User-Agent", in: req.headers) == SubscriptionIdentity.userAgent)
                    #expect(Self.header("x-opencode-session", in: req.headers)?.isEmpty == false)
                }

                let file = try #require(SubscriptionAccountStore.shared.account(id: result.accountID))
                #expect(file.account.subject == "wrk_123")
                #expect(file.account.email == "Studio Workspace")
                #expect(file.models.map(\.identifier) == ["gpt-6-luna", "claude-haiku-5-5", "deepseek-v4-pro"])
                #expect(file.models.map(\.isEnabled) == [true, true, false])
                #expect(file.models.map(\.wireFormat) == ["responses", "chatCompletions", "chatCompletions"])
                #expect(file.models[0].capabilities == [.visual, .tool])
                #expect(file.models[2].capabilities == [.tool, .preservedThinking])

                // Verify dual routing endpoints on generated CloudModels.
                let luna = try #require(manager.cloudModel(identifier: SubscriptionModelID(accountID: result.accountID, modelIdentifier: "gpt-6-luna").id))
                let haiku = try #require(manager.cloudModel(identifier: SubscriptionModelID(accountID: result.accountID, modelIdentifier: "claude-haiku-5-5").id))
                #expect(luna.response_format == .responses && luna.endpoint == "https://opencode.ai/inference/go/openai/v1/responses")
                #expect(haiku.response_format == .chatCompletions && haiku.endpoint == "https://opencode.ai/inference/go/openai/v1/chat/completions")
                #expect(await source.signOut(accountID: result.accountID) == true)
            }
        }
    }

    @Test
    func `catalog without featured flag enables all up to 12 or first 8 when larger`() throws {
        func payload(count: Int) throws -> Data {
            let items = (0 ..< count).map { idx in
                ["id": "m-\(idx)", "name": "Model \(idx)", "type": "chat", "recommended_api": "chat-completions"] as [String: Any]
            }
            return try JSONSerialization.data(withJSONObject: ["data": items])
        }
        let small = try #require(OpenCodeGoSubscriptionClient.parseModels(in: try payload(count: 10)))
        #expect(small.filter(\.isEnabled).count == 10)
        let large = try #require(OpenCodeGoSubscriptionClient.parseModels(in: try payload(count: 15)))
        #expect(large.filter(\.isEnabled).count == 8)
        #expect(large.prefix(8).allSatisfy(\.isEnabled) && large.dropFirst(8).allSatisfy { !$0.isEnabled })
    }

    // MARK: Dual Routing, Session Header & User-Agent on Main Chat + Auxiliary

    @Test @MainActor
    func `main chat sends conversationID and auxiliary inference sends fresh UUID in x-opencode-session with FlowDown User-Agent`() async throws {
        let accountID = "3C4D5E6F-7081-49AB-CDEF-3456789012CD"
        let responsesID = SubscriptionModelID(accountID: accountID, modelIdentifier: "gpt-6-luna").id
        let chatID = SubscriptionModelID(accountID: accountID, modelIdentifier: "claude-haiku-5-5").id
        let account = ManagedModelFile(
            objectId: accountID,
            provider: SubscriptionProvider.openCodeGo.rawValue,
            account: .init(subject: "wrk_1", email: "Workspace", clientID: ""),
            models: [
                .init(identifier: "gpt-6-luna", name: "GPT-6 Luna", capabilities: [.visual, .tool], contextLength: 1_000_000, isEnabled: true, wireFormat: "responses"),
                .init(identifier: "claude-haiku-5-5", name: "Claude Haiku 5.5", capabilities: [.visual, .tool], contextLength: 1_000_000, isEnabled: true, wireFormat: "chatCompletions"),
            ],
        )
        let server = SubscriptionServer([
            .events(SubscriptionEvents.text("Responses reply")),
            .events([Self.chatChunk("Chat reply", finishReason: "stop"), "data: [DONE]\n\n"]),
            .events([Self.chatChunk("Auxiliary reply", finishReason: "stop"), "data: [DONE]\n\n"]),
        ])

        try await T.with(accounts: [account], server: server) { manager in
            var capturedConvID = ""
            try await S.run(tools: [], dynamicInfo: false, script: S.Script([])) { h in
                capturedConvID = h.conversation.id
                h.engine.httpClient = server

                // 1. Main chat on Responses model.
                h.session.models.chat = responsesID
                let firstDone = ConvTest.Flag()
                let queue = DataAreaQueue.conversation(h.conversation.id)
                h.session.doInfere(modelID: responsesID, inputObject: .init(text: "Hello responses")) {
                    queue.enqueue { DispatchQueue.main.async { firstDone.value = true } }
                }
                try await ConvTest.waitUntil(timeout: .seconds(30)) { firstDone.value }

                // 2. Main chat on Chat Completions model.
                h.session.models.chat = chatID
                let secondDone = ConvTest.Flag()
                h.session.doInfere(modelID: chatID, inputObject: .init(text: "Hello completions")) {
                    queue.enqueue { DispatchQueue.main.async { secondDone.value = true } }
                }
                try await ConvTest.waitUntil(timeout: .seconds(30)) { secondDone.value }
            }

            // 3. Auxiliary inference (ChatClientKit path).
            let aux = try await manager.infer(with: chatID, input: [.user(content: .text("Summarize"))])
            #expect(aux.text == "Auxiliary reply")

            try #require(server.requests.count == 3)
            #expect(server.requests[0].url.absoluteString == "https://opencode.ai/inference/go/openai/v1/responses")
            #expect(server.requests[1].url.absoluteString == "https://opencode.ai/inference/go/openai/v1/chat/completions")
            #expect(server.requests[2].url.absoluteString == "https://opencode.ai/inference/go/openai/v1/chat/completions")

            for req in server.requests {
                let ua = Self.header("User-Agent", in: req.headers)
                #expect(ua == SubscriptionIdentity.userAgent && ua != "kwwk-coding-agent")
            }
            #expect(Self.header("x-opencode-session", in: server.requests[0].headers) == capturedConvID)
            #expect(Self.header("x-opencode-session", in: server.requests[1].headers) == capturedConvID)
            let auxSession = try #require(Self.header("x-opencode-session", in: server.requests[2].headers))
            #expect(!auxSession.isEmpty && auxSession != capturedConvID && UUID(uuidString: auxSession) != nil)
        }
    }

    // MARK: Error Mapping & Notices Across Providers

    @Test
    func `OpenCode Go error mapping and multi-provider SubscriptionNotice codes work accurately`() {
        #expect(SubscriptionRequestFailure.error(status: 401, details: .init([:]), provider: .openCodeGo) == .signInExpired(.openCodeGo))
        #expect(SubscriptionRequestFailure.error(status: 402, details: .init([:]), provider: .openCodeGo) == .usageLimitReached(.openCodeGo))
        #expect(SubscriptionRequestFailure.error(status: 429, details: .init([:]), provider: .openCodeGo) == .usageLimitReached(.openCodeGo))
        #expect(SubscriptionRequestFailure.error(
            status: 403,
            details: .init(["type": "EntitlementError", "message": "OpenCode Go subscription required."]),
            provider: .openCodeGo,
        ) == .subscriptionUnavailable(.openCodeGo))
        #expect(SubscriptionRequestFailure.error(
            status: 403,
            details: .init(["error": ["message": "Region restricted; enable Global in Console."]]),
            provider: .openCodeGo,
        ) == .requestRefused("Region restricted; enable Global in Console."))

        let orModel = SubscriptionModelID(accountID: "ACC-OR", modelIdentifier: "vendor/m").id
        let kimiModel = SubscriptionModelID(accountID: "ACC-KM", modelIdentifier: "k3.2-flash").id
        let ocModel = SubscriptionModelID(accountID: "ACC-OC", modelIdentifier: "gpt-6-luna").id

        let orBalance = SubscriptionNotice(code: SubscriptionRequestFailure.code(of: SubscriptionError.balanceOrLimitReached(.openRouter))!, modelID: orModel)
        #expect(orBalance?.provider == .openRouter && orBalance?.reason == .balanceOrLimit)
        let orExpired = SubscriptionNotice(code: SubscriptionRequestFailure.code(of: SubscriptionError.signInExpired(.openRouter))!, modelID: orModel)
        #expect(orExpired?.provider == .openRouter && orExpired?.reason == .signInExpired)

        let kimiLimit = SubscriptionNotice(code: SubscriptionRequestFailure.code(of: SubscriptionError.usageLimitReached(.kimiCode))!, modelID: kimiModel)
        #expect(kimiLimit?.provider == .kimiCode && kimiLimit?.reason == .usageLimit)
        let kimiExpired = SubscriptionNotice(code: SubscriptionRequestFailure.code(of: SubscriptionError.signInExpired(.kimiCode))!, modelID: kimiModel)
        #expect(kimiExpired?.provider == .kimiCode && kimiExpired?.reason == .signInExpired)

        let ocLimit = SubscriptionNotice(code: SubscriptionRequestFailure.code(of: SubscriptionError.usageLimitReached(.openCodeGo))!, modelID: ocModel)
        #expect(ocLimit?.provider == .openCodeGo && ocLimit?.reason == .usageLimit)
        let ocSub = SubscriptionNotice(code: SubscriptionRequestFailure.code(of: SubscriptionError.subscriptionUnavailable(.openCodeGo))!, modelID: ocModel)
        #expect(ocSub?.provider == .openCodeGo && ocSub?.reason == .subscriptionUnavailable)
        let ocExpired = SubscriptionNotice(code: SubscriptionRequestFailure.code(of: SubscriptionError.signInExpired(.openCodeGo))!, modelID: ocModel)
        #expect(ocExpired?.provider == .openCodeGo && ocExpired?.reason == .signInExpired)
    }
}
