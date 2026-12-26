@testable import ChatClientKit
import Combine
@preconcurrency @testable import FlowDown
import Foundation
import KWWKAI
import os
@testable import Storage
import Testing
import UIKit

/// Kimi Code regions, real FlowDown User-Agent, verification & 404 probe fallback, 7 built-in models, thinking preservation, and errors.
@Suite(.serialized, .globalAppState)
struct KimiCodeSubscriptionTests {
    typealias S = FDConvSessionTests
    typealias T = SubscriptionTest

    final class FakeKimiServer: @unchecked Sendable {
        struct Recorded {
            let host: String
            let path: String
            let method: String
            let headers: [String: String]
            let body: [String: Any]?
        }

        struct State {
            var requests: [Recorded] = []
            var modelsStatus = 200
            var modelsPayload: [String: Any] = ["data": []]
            var probeStatus = 200
            var probePayload: [String: Any] = ["id": "resp_probe", "status": "completed"]
        }

        let globalHost = "kimi-global-\(UUID().uuidString.prefix(8).lowercased()).example.com"
        let chinaHost = "kimi-china-\(UUID().uuidString.prefix(8).lowercased()).example.com"
        let state = OSAllocatedUnfairLock(uncheckedState: State())

        init() {
            KimiStubProtocol.setServer(self, host: globalHost)
            KimiStubProtocol.setServer(self, host: chinaHost)
        }

        func update(_ change: (inout State) -> Void) { state.withLockUnchecked { change(&$0) } }
        func read<Value>(_ body: (State) -> Value) -> Value { state.withLockUnchecked { body($0) } }

        var client: KimiCodeSubscriptionClient {
            let endpoints = KimiCodeSubscriptionClient.Endpoints(
                globalBase: URL(string: "https://\(globalHost)/coding/v1")!,
                chinaBase: URL(string: "https://\(chinaHost)/coding/v1")!,
            )
            return KimiCodeSubscriptionClient(endpoints: endpoints) { $0.protocolClasses = [KimiStubProtocol.self] }
        }

        fileprivate func reply(to request: URLRequest, body: Data) -> (Int, Data) {
            state.withLockUnchecked { state in
                let host = request.url?.host ?? ""
                let path = request.url?.path ?? ""
                let parsedBody = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
                state.requests.append(Recorded(
                    host: host, path: path, method: request.httpMethod ?? "GET",
                    headers: request.allHTTPHeaderFields ?? [:], body: parsedBody,
                ))
                if path.hasSuffix("/models") {
                    return (state.modelsStatus, Self.json(state.modelsPayload))
                }
                if path.hasSuffix("/responses") {
                    return (state.probeStatus, Self.json(state.probePayload))
                }
                return (404, Self.json(["error": ["message": "Not Found"]]))
            }
        }

        private static func json(_ object: [String: Any]) -> Data {
            try! JSONSerialization.data(withJSONObject: object)
        }
    }

    final class KimiStubProtocol: URLProtocol {
        private static let servers = OSAllocatedUnfairLock(uncheckedState: [String: FakeKimiServer]())

        static func setServer(_ server: FakeKimiServer, host: String) {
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

    private static func expectRealIdentity(_ headers: [String: String], sourceLocation: SourceLocation = #_sourceLocation) {
        let ua = headers.first { $0.key.caseInsensitiveCompare("User-Agent") == .orderedSame }?.value ?? ""
        #expect(ua == SubscriptionIdentity.userAgent && ua.hasPrefix("FlowDown/"), sourceLocation: sourceLocation)
        #expect(!ua.lowercased().contains("kimi"), sourceLocation: sourceLocation)
        #expect(!headers.keys.contains { $0.caseInsensitiveCompare("X-Msh-Platform") == .orderedSame }, sourceLocation: sourceLocation)
    }

    // MARK: Regions & Built-in Catalog

    @Test
    func `regions use official coding hosts and exact 7 built-in models with 5 enabled and 2 disabled`() {
        #expect(KimiCodeRegion.global.responsesURL.absoluteString == "https://api.kimi.ai/coding/v1/responses")
        #expect(KimiCodeRegion.china.responsesURL.absoluteString == "https://api.kimi.com/coding/v1/responses")
        #expect(KimiCodeRegion.global.consoleURL.absoluteString == "https://www.kimi.ai/code/console")
        #expect(KimiCodeRegion.china.consoleURL.absoluteString == "https://www.kimi.com/code/console")
        #expect(!KimiCodeRegion.global.responsesURL.absoluteString.contains("moonshot"))
        #expect(!KimiCodeRegion.china.responsesURL.absoluteString.contains("moonshot"))
        #expect(KimiCodeRegion.defaultRegion(for: Locale(identifier: "zh_CN")) == .china)
        #expect(KimiCodeRegion.defaultRegion(for: Locale(identifier: "en_US")) == .global)

        let builtIn = KimiCodeSubscriptionClient.builtInModels
        #expect(builtIn.map(\.identifier) == [
            "k3.2-flash", "k3.1-pro", "k3.1-pro-highspeed", "kimi-for-coding", "kimi-for-coding-highspeed", "k3", "k3-256k",
        ])
        #expect(builtIn.allSatisfy { !$0.identifier.contains("[1m]") })
        #expect(builtIn.filter(\.isEnabled).map(\.identifier) == [
            "k3.2-flash", "k3.1-pro", "k3.1-pro-highspeed", "kimi-for-coding", "kimi-for-coding-highspeed",
        ])
        #expect(builtIn.filter { !$0.isEnabled }.map(\.identifier) == ["k3", "k3-256k"])
        #expect(builtIn.allSatisfy { $0.capabilities == [.visual, .tool, .preservedThinking] })
        #expect(builtIn.prefix(3).allSatisfy { $0.mandatoryReasoning == true })
    }

    // MARK: Verification & Account Source

    @Test(.timeLimit(.minutes(1))) @MainActor
    func `verify handles models 200, 404 minimal probe fallback without disabling thinking, and blocks 401 and 403 before saving`() async throws {
        try await SyncedDevice.with("kimi-verify") { device in
            SyncSettings.setSyncEnabled(false)
            let erase = SubscriptionAccountStore.eraseCredentials
            let (defaults, suite) = try StorageUnitTestSupport.makeDefaults("KimiSignIns")
            defer {
                SubscriptionAccountStore.eraseCredentials = erase
                defaults.removePersistentDomain(forName: suite)
            }
            try await T.with(accounts: []) { manager in
                ModelManager.ModelIdentifier.defaultModelForConversation = ""
                let server = FakeKimiServer()
                let credentials = SubscriptionCredentialMemoryStore()
                let sessions = SubscriptionSessions(store: credentials, kimiCodeClient: server.client)
                let signIn = SubscriptionSignIn(sessions: sessions, presenter: ChatGPTTestBrowser { _ in }, notifications: NotificationCenter())
                let source = SubscriptionAccountSource(sessions: sessions, signIn: signIn, defaults: defaults)
                source.connect(to: manager)
                _ = try await device.launch()

                // 1. 401 blocked before saving .fdmm or Keychain.
                server.update { $0.modelsStatus = 401 }
                await #expect(throws: SubscriptionError.self) {
                    _ = try await source.connectToken(to: .kimiCode, token: "sk-kimi-bad", region: .china)
                }
                #expect(try source.accounts.value.isEmpty && credentials.accountIDs().isEmpty)

                // 2. 403 blocked before saving .fdmm or Keychain.
                server.update { $0.modelsStatus = 403 }
                await #expect(throws: SubscriptionError.notEligible(.kimiCode)) {
                    _ = try await source.connectToken(to: .kimiCode, token: "sk-kimi-noplan", region: .global)
                }
                #expect(try source.accounts.value.isEmpty && credentials.accountIDs().isEmpty)

                // 3. 404 from /models falls back to minimal probe on /responses without disabling thinking.
                server.update {
                    $0.requests = []
                    $0.modelsStatus = 404
                    $0.probeStatus = 200
                }
                let connected = try await source.connectToken(to: .kimiCode, token: "sk-kimi-probe-1", region: .china)
                let reqs = server.read { $0.requests }
                #expect(reqs.count == 2)
                #expect(reqs[0].host == server.chinaHost && reqs[0].path == "/coding/v1/models")
                #expect(reqs[1].host == server.chinaHost && reqs[1].path == "/coding/v1/responses")
                Self.expectRealIdentity(reqs[0].headers)
                Self.expectRealIdentity(reqs[1].headers)
                let probeBody = try #require(reqs[1].body)
                #expect(probeBody["model"] as? String == "k3.2-flash")
                #expect(probeBody["max_output_tokens"] as? Int == 16)
                #expect(probeBody["stream"] as? Bool == false)
                #expect(probeBody["thinking"] == nil && probeBody["reasoning"] == nil)

                let file = try #require(SubscriptionAccountStore.shared.account(id: connected.accountID))
                #expect(file.account.region == "china")
                #expect(file.account.subject == "china:\(SubscriptionIdentity.sha256Hex("sk-kimi-probe-1"))")
                #expect(file.models.filter(\.isEnabled).count == 5)
                #expect(file.models.filter { !$0.isEnabled }.map(\.identifier) == ["k3", "k3-256k"])
                #expect(source.account(connected.accountID)?.usageURL.absoluteString == "https://www.kimi.com/code/console")

                // 4. Refresh with 200 /models merges display name while keeping user switches intact.
                let k3ID = SubscriptionModelID(accountID: connected.accountID, modelIdentifier: "k3").id
                source.setModel(k3ID, isOn: true, accountID: connected.accountID)
                server.update {
                    $0.modelsStatus = 200
                    $0.modelsPayload = ["data": [["id": "k3.2-flash", "display_name": "K3.2 Flash Live", "context_length": 1_000_000]]]
                }
                try await source.refreshModels(of: connected.accountID)
                let refreshed = try #require(SubscriptionAccountStore.shared.account(id: connected.accountID))
                #expect(refreshed.models.first { $0.identifier == "k3.2-flash" }?.name == "K3.2 Flash Live")
                #expect(refreshed.models.first { $0.identifier == "k3" }?.isEnabled == true)
                #expect(refreshed.models.first { $0.identifier == "k3-256k" }?.isEnabled == false)

                #expect(await source.signOut(accountID: connected.accountID) == true)
            }
        }
    }

    // MARK: Chat, Auxiliary Thinking & Error Mapping

    @Test @MainActor
    func `chat and auxiliary title generation send FlowDown User-Agent and never disable thinking`() async throws {
        let accountID = "2B3C4D5E-6F70-489A-BCDE-2345678901BC"
        let modelID = SubscriptionModelID(accountID: accountID, modelIdentifier: "k3.2-flash").id
        let account = ManagedModelFile(
            objectId: accountID,
            provider: SubscriptionProvider.kimiCode.rawValue,
            account: .init(subject: "global:hash", email: "", clientID: "", region: "global"),
            models: KimiCodeSubscriptionClient.builtInModels,
        )
        let titleEvent = SubscriptionEvents.calls([KWWKToolBridgeTests.Call("call_1", ConversationMetadataToolCall.name, #"{"title":"Kimi Title","icon":"✨"}"#)])
        let server = SubscriptionServer([.events(SubscriptionEvents.text("Kimi answer")), .events(titleEvent)])
        try await T.with(accounts: [account], server: server) { _ in
            try await S.run(tools: [], dynamicInfo: false, script: S.Script([])) { h in
                h.session.models.chat = modelID
                h.engine.httpClient = server
                let finished = ConvTest.Flag()
                let queue = DataAreaQueue.conversation(h.conversation.id)
                h.session.doInfere(modelID: modelID, inputObject: .init(text: "Explain Swift")) {
                    queue.enqueue { DispatchQueue.main.async { finished.value = true } }
                }
                try await ConvTest.waitUntil(timeout: .seconds(30)) { finished.value }

                let meta = await h.session.generateConversationMetadata()
                #expect(meta == ConversationMetadata(title: "Kimi Title", icon: "✨"))
            }

            try #require(server.requests.count == 2)
            for request in server.requests {
                #expect(request.url.absoluteString == "https://api.kimi.ai/coding/v1/responses")
                Self.expectRealIdentity(request.headers)
                #expect(request.body["thinking"] == nil && request.body["reasoning"] == nil && request.body["reasoning_effort"] == nil)
            }
            // Tools on Kimi Code must NOT be wrapped into ChatGPT's `namespace: "flowdown"`.
            let titleTools = server.requests[1].body["tools"] as? [[String: Any]] ?? []
            #expect(titleTools.first?["type"] as? String == "function")
            #expect(titleTools.first?["name"] as? String == ConversationMetadataToolCall.name)
        }
    }

    @Test
    func `Kimi Code error mapping handles 2MB limit, quota vs concurrency 429, 403 non-expiry, and 401 expiry without retry`() async throws {
        let tooLarge = SubscriptionRequestFailure.error(
            status: 400,
            details: .init(["error": ["message": "request body exceeds limit 2097152 bytes"]]),
            provider: .kimiCode,
        )
        #expect(tooLarge == .payloadTooLarge(.kimiCode))

        let tooLarge413 = SubscriptionRequestFailure.error(
            status: 413,
            details: .init([:]),
            provider: .kimiCode,
        )
        #expect(tooLarge413 == .payloadTooLarge(.kimiCode))

        let quota = SubscriptionRequestFailure.error(
            status: 429,
            details: .init(["error": ["message": "5-hour usage quota exhausted"]]),
            provider: .kimiCode,
        )
        #expect(quota == .usageLimitReached(.kimiCode))

        let concurrency = SubscriptionRequestFailure.error(
            status: 429,
            details: .init(["error": ["message": "concurrent request limit exceeded, please retry"]]),
            provider: .kimiCode,
        )
        #expect(concurrency == .temporarilyUnavailable(.kimiCode))

        let forbidden = SubscriptionRequestFailure.error(
            status: 403,
            details: .init(["error": ["message": "Current plan does not support 1M context"]]),
            provider: .kimiCode,
        )
        #expect(forbidden == .requestRefused("Current plan does not support 1M context"))

        // 401 marks permanent token expired without sending a duplicate request, and strips X-Msh-Platform.
        let store = SubscriptionCredentialMemoryStore()
        let sessions = SubscriptionSessions(store: store)
        try sessions.adopt(.permanentToken("sk-kimi-expired", provider: .kimiCode, subject: "global:x"), for: "kimi-acc")
        let server = SubscriptionServer([.status(401, #"{"error":{"message":"Unauthorized"}}"#)])
        let client = SubscriptionRequestClient(
            accountID: "kimi-acc", provider: .kimiCode, responseFormat: .responses,
            tokens: sessions, inner: server,
        )
        do {
            _ = try await client.stream(
                url: KimiCodeRegion.global.responsesURL, method: "POST",
                headers: ["X-Msh-Platform": "spoof", "User-Agent": "wrong-agent"],
                body: Data(#"{"model":"k3.2-flash","input":"hi"}"#.utf8), cancellation: nil,
            )
            Issue.record("expected 401 failure")
        } catch let failure as ProviderFailure {
            #expect(failure.message == SubscriptionError.signInExpired(.kimiCode).errorDescription)
        }
        #expect(server.requests.count == 1)
        Self.expectRealIdentity(try #require(server.requests.first?.headers))
        #expect(sessions.state(for: "kimi-acc") == .expired)
    }

    @Test
    func `Kimi Code pre-flight 2MB guard compresses oversized inline PNG and rejects unshrinkable payloads locally`() async throws {
        // 1. Oversized > 2 MB inline PNG image gets downscaled/JPEG-compressed under 2 MB and sent cleanly.
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 2400, height: 1800))
        let bigPNG = renderer.pngData { ctx in
            for stripe in 0 ..< 120 {
                UIColor(hue: CGFloat(stripe) / 120.0, saturation: 0.9, brightness: 0.9, alpha: 1).setFill()
                ctx.fill(CGRect(x: 0, y: stripe * 15, width: 2400, height: 15))
            }
            // Add high-frequency detail so PNG exceeds 1.6 MB raw (> 2.1 MB base64).
            for x in stride(from: 0, to: 2400, by: 6) {
                UIColor(white: CGFloat((x * 37) % 255) / 255.0, alpha: 1).setFill()
                ctx.fill(CGRect(x: x, y: (x * 13) % 1750, width: 4, height: 40))
            }
        }
        var imageBody = try JSONSerialization.data(withJSONObject: [
            "model": "k3.2-flash",
            "input": [[
                "role": "user",
                "content": [[
                    "type": "input_image",
                    "image_url": "data:image/png;base64,\(bigPNG.base64EncodedString())",
                ]],
            ]],
        ])
        // Ensure body exceeds 2 MB even if PNG compresses efficiently by repeating the image attachment if needed.
        var attachments: [[String: Any]] = [["type": "input_image", "image_url": "data:image/png;base64,\(bigPNG.base64EncodedString())"]]
        while imageBody.count <= KimiCodePayloadGuard.maxPayloadBytes {
            attachments.append(["type": "input_image", "image_url": "data:image/png;base64,\(bigPNG.base64EncodedString())"])
            imageBody = try JSONSerialization.data(withJSONObject: [
                "model": "k3.2-flash",
                "input": [["role": "user", "content": attachments]],
            ])
        }
        #expect(imageBody.count > KimiCodePayloadGuard.maxPayloadBytes)

        let okServer = SubscriptionServer([.events(SubscriptionEvents.text("Compressed ok"))])
        let okClient = SubscriptionRequestClient(
            accountID: "kimi-ok", provider: .kimiCode, responseFormat: .responses,
            tokens: FakeSubscriptionTokens(), inner: okServer,
        )
        let (_, stream) = try await okClient.stream(
            url: KimiCodeRegion.global.responsesURL, method: "POST",
            headers: [:], body: imageBody, cancellation: nil,
        )
        for try await _ in parseSSE(bytes: stream) {}
        let sent = try #require(okServer.requests.first)
        #expect(sent.data.count <= KimiCodePayloadGuard.maxPayloadBytes)
        let sentText = String(decoding: sent.data, as: UTF8.self)
        #expect(sentText.contains("data:image/jpeg;base64,"))

        // 2. Unshrinkable > 2 MB text payload fails locally with .payloadTooLarge(.kimiCode) and sends 0 requests.
        let hugeTextBody = try JSONSerialization.data(withJSONObject: [
            "model": "k3.2-flash",
            "input": String(repeating: "a", count: KimiCodePayloadGuard.maxPayloadBytes + 1024),
        ])
        let blockedServer = SubscriptionServer([])
        let blockedClient = SubscriptionRequestClient(
            accountID: "kimi-big", provider: .kimiCode, responseFormat: .responses,
            tokens: FakeSubscriptionTokens(), inner: blockedServer,
        )
        do {
            _ = try await blockedClient.stream(
                url: KimiCodeRegion.global.responsesURL, method: "POST",
                headers: [:], body: hugeTextBody, cancellation: nil,
            )
            Issue.record("expected local payloadTooLarge failure")
        } catch let failure as ProviderFailure {
            #expect(failure.message == SubscriptionError.payloadTooLarge(.kimiCode).errorDescription)
        }
        #expect(blockedServer.requests.isEmpty, "must reject locally without uploading > 2 MB")
    }
}
