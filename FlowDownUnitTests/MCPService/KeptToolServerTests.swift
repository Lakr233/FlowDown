@preconcurrency @testable import FlowDown
import Foundation
import MCP
import os
@testable import Storage
import Testing

/// The default model and the tool servers. The ones named `control, …` run the same steps without the trigger.
@Suite(.serialized, .globalAppState)
struct KeptToolServerTests {
    // MARK: iCloud Unavailable And Back

    @Test @MainActor
    func `when iCloud is unavailable for a while the default model, tool servers and sign-ins stay`() async throws {
        let result = try await Self.iCloudGoesAndReturns("return", unavailable: true)
        try #require(result.modelIsBack && result.serverIsBack)
        // Today: "" (or another model), off, nil, nil.
        #expect(result.defaultModel == result.chosenModel, "default model: \"\(result.defaultModel)\", chosen: \"\(result.chosenModel)\"")
        #expect(result.isServerOn, "tool server switched on: \(result.isServerOn)")
        #expect(result.accessToken == "my-access-token", "sign-in of the tool server: \(result.accessToken ?? "nil")")
        #expect(result.clientID == "my-client-id", "Client ID typed by hand: \(result.clientID ?? "nil")")
    }

    @Test @MainActor
    func `control, an account notification without a change keeps default model, tool servers and sign-ins`() async throws {
        let result = try await Self.iCloudGoesAndReturns("return-control", unavailable: false)
        #expect(result.modelIsBack && result.serverIsBack)
        #expect(result.defaultModel == result.chosenModel)
        #expect(result.isServerOn)
        #expect(result.accessToken == "my-access-token")
        #expect(result.clientID == "my-client-id")
    }

    private struct AfterReturn {
        var chosenModel = ""
        var modelIsBack = false
        var serverIsBack = false
        var defaultModel = ""
        var isServerOn = false
        var accessToken: String?
        var clientID: String?
    }

    @MainActor
    private static func iCloudGoesAndReturns(_ label: String, unavailable: Bool) async throws -> AfterReturn {
        var result = AfterReturn()
        try await SyncedDevice.with(label) { device in
            let iCloud = try await device.open()
            try #require(iCloud.kind == .iCloud)
            let model = CloudModel(
                deviceId: "device-a", model_identifier: "audit/default", endpoint: "https://api.example.invalid/v1/chat/completions",
                token: "key", name: "My Default Model",
            )
            ModelManager.shared.insertCloudModel(model)
            let endpoint = "https://mcp.example.invalid/mcp"
            let server = MCPService.shared.create {
                $0.update(\.name, to: "My Server")
                $0.update(\.endpoint, to: endpoint)
                $0.update(\.isEnabled, to: true)
            }
            await SmallFilesCoordinator.shared.waitForPendingWrites()
            ModelManager.ModelIdentifier.defaultModelForConversation = model.id
            device.signIns.setTokens(MCPOAuthTokenRecord(
                endpoint: endpoint, resource: endpoint, issuer: nil, accessToken: "my-access-token", refreshToken: "my-refresh-token",
                expiresAt: nil, scopes: [], clientID: "my-client-id", tokenEndpoint: nil,
            ), for: server.id)
            device.signIns.setClient(MCPOAuthClientRecord(
                clientID: "my-client-id", clientSecret: "my-client-secret", tokenEndpointAuthMethod: "client_secret_basic",
                source: .manual, issuer: nil, endpoint: endpoint,
            ), for: server.id)
            await device.settle()
            try #require(ModelManager.ModelIdentifier.defaultModelForConversation == model.id)
            try #require(MCPService.shared.isEnabled(for: server.id))
            try #require(device.signIns.tokens(for: server.id) != nil && device.signIns.client(for: server.id) != nil)

            let account = device.account.withLock { $0 }
            let between = try await device.changeAccount(container: unavailable ? nil : account.container, token: account.token)
            try #require(between.kind == (unavailable ? .local : .iCloud))
            // Removing sign-ins runs in the background: give it its time before iCloud returns.
            for _ in 0 ..< 30 where device.signIns.tokens(for: server.id) != nil {
                try await Task.sleep(for: .milliseconds(100))
            }
            let back = try await device.changeAccount(container: account.container, token: account.token)
            try #require(back.kind == .iCloud)

            result = AfterReturn(
                chosenModel: model.id,
                modelIsBack: ModelManager.shared.cloudModel(identifier: model.id) != nil,
                serverIsBack: MCPService.shared.server(with: server.id) != nil,
                defaultModel: ModelManager.ModelIdentifier.defaultModelForConversation,
                isServerOn: MCPService.shared.isEnabled(for: server.id),
                accessToken: device.signIns.tokens(for: server.id)?.accessToken,
                clientID: device.signIns.client(for: server.id)?.clientID,
            )
        }
        return result
    }

    // MARK: A Tool Server Changed On Another Device

    @Test @MainActor
    func `a tool server whose address was changed on another device is used at its new address`() async throws {
        let result = try await Self.changeAddressOnAnotherDevice("address", isConnected: true)
        // Today: the new address is never connected and the old connection stays in use.
        #expect(result.newConnects > 0, "connections to the new address: \(result.newConnects)")
        #expect(result.inUse == "new", "address used for tool calls: \(result.inUse)")
        #expect(!result.isOldConnected, "still connected to the old address: \(result.isOldConnected)")
    }

    @Test @MainActor
    func `control, a tool server whose address changed while it was off is used at its new address`() async throws {
        let result = try await Self.changeAddressOnAnotherDevice("address-control", isConnected: false)
        #expect(result.newConnects > 0)
        #expect(result.inUse == "new", "address used for tool calls: \(result.inUse)")
        #expect(!result.isOldConnected)
    }

    private struct AfterAddressChange {
        var newConnects = 0
        var inUse = ""
        var isOldConnected = false
    }

    @MainActor
    private static func changeAddressOnAnotherDevice(_ label: String, isConnected: Bool) async throws -> AfterAddressChange {
        var result = AfterAddressChange()
        try await SyncedDevice.with(label) { device in
            let area = try await device.open()
            let oldAddress = "https://old.example.invalid/mcp"
            let newAddress = "https://new.example.invalid/mcp"
            let old = MCPTestSpy(toolNames: ["old_tool"])
            let new = MCPTestSpy(toolNames: ["new_tool"])
            let fixture = MCPServiceFixture(routes: [oldAddress: [old], newAddress: [new]])
            defer { fixture.tearDown() }
            let service = fixture.service
            let server = try await fixture.insertSyncedServer(name: "Shared Server", endpoint: oldAddress, isEnabled: true)
            if isConnected {
                service.setEnabled(true, for: server.id)
                try #require(await MCPTest.eventually { await MCPTest.isRegistered(old, for: server.id) })
            }

            let changed = ModelContextServer(name: "Shared Server", endpoint: newAddress, isEnabled: true)
            changed.update(\.objectId, to: server.id)
            changed.update(\.creation, to: server.creation)
            let later = Date.now.addingTimeInterval(60)
            changed.markModified(later)
            let file = MCPServerFile(server: changed, modifiedMs: ConversationTimestamp.milliseconds(of: later), hasSecret: false, stripSecrets: true)
            let data = try file.encode()
            let url = SmallFileKind.mcp.fileURL(in: area, id: server.id)
            try await DataAreaQueue.smallFiles(.mcp).perform { try DataAreaFiles.writeSmallFile(data, to: url) }
            await SmallFilesCoordinator.shared.reloadNow(kinds: [.mcp])
            try #require(service.server(with: server.id)?.endpoint == newAddress)
            if !isConnected { service.setEnabled(true, for: server.id) }

            // A new conversation asks for its tool servers, as before every reply.
            _ = await service.prepareForConversation()
            _ = await MCPTest.eventually(deadline: .seconds(3)) { await MCPTest.isRegistered(new, for: server.id) }
            let current = service.connections[server.id]
            result = AfterAddressChange(
                newConnects: new.connectCount,
                inUse: current === new ? "new" : current === old ? "old" : "none",
                isOldConnected: old.isConnected,
            )
        }
        return result
    }

    // MARK: A Token Server That Refuses For A Moment

    @Test(arguments: [429, 403])
    func `a tool server stays signed in when its sign-in server refuses for a moment`(status: Int) async throws {
        let result = try await Self.refuseOnce(status: status, error: status == 429 ? "slow_down" : "temporarily_unavailable")
        // Today: nil, the sign-in is deleted.
        #expect(result.refreshToken == result.seeded, "stored refresh token after \(status): \(result.refreshToken ?? "nil"), before: \(result.seeded)")
        #expect(result.connectsLater, "connects again without a new sign-in: \(result.connectsLater)")
        #expect(result.signInSheets == 0)
    }

    @Test
    func `control, a tool server stays signed in when its sign-in server is down`() async throws {
        let result = try await Self.refuseOnce(status: 503, error: "server_error")
        #expect(result.refreshToken == result.seeded, "stored refresh token: \(result.refreshToken ?? "nil")")
        #expect(result.connectsLater)
        #expect(result.signInSheets == 0)
    }

    @Test
    func `control, a sign-in the server has ended is deleted`() async throws {
        let result = try await Self.refuseOnce(status: 400, error: "invalid_grant")
        #expect(result.refreshToken == nil)
        #expect(!result.connectsLater)
    }

    private struct AfterRefusal {
        var seeded: String
        var refreshToken: String?
        var connectsLater: Bool
        var signInSheets: Int
    }

    /// The access token has expired; the token server answers `status` to the refresh, then works again.
    private static func refuseOnce(status: Int, error: String) async throws -> AfterRefusal {
        let backend = MCPOAuthTestServer()
        let store = MCPOAuthMemoryStore()
        let presenter = MCPOAuthStubPresenter(server: backend)
        let manager = MCPOAuthManager(store: store, presenter: presenter, configureSession: {
            MCPOAuthStubProtocol.configure($0)
            $0.protocolClasses = [RefusingTokenServer.self] + ($0.protocolClasses ?? [])
        })
        let endpoint = backend.endpoint.absoluteString
        let server = ModelContextServer(name: "OAuth MCP", endpoint: endpoint)
        backend.registerClient("existing-client")
        let seeded = backend.issueTokens().refresh
        store.setClient(MCPOAuthClientRecord(
            clientID: "existing-client", clientSecret: nil, tokenEndpointAuthMethod: "none", source: .dynamic,
            issuer: backend.issuer.absoluteString, endpoint: endpoint,
        ), for: server.id)
        store.setTokens(MCPOAuthTokenRecord(
            endpoint: endpoint, resource: endpoint, issuer: backend.issuer.absoluteString, accessToken: "expired", refreshToken: seeded,
            expiresAt: Date.now.addingTimeInterval(-3600), scopes: [], clientID: "existing-client", tokenEndpoint: "https://\(backend.authHost)/token",
        ), for: server.id)

        func connect() async throws {
            let connection = MCPConnection(config: server) { try $0.createTransport(oauth: manager) }
            try await connection.connect()
            connection.disconnect()
        }

        RefusingTokenServer.refuse(host: backend.authHost, with: (status, error))
        defer { RefusingTokenServer.refuse(host: backend.authHost, with: nil) }
        await #expect(throws: (any Error).self) { try await connect() }
        try #require(RefusingTokenServer.refusals(host: backend.authHost) > 0)
        let kept = store.tokens(for: server.id)?.refreshToken

        RefusingTokenServer.refuse(host: backend.authHost, with: nil)
        var connectsLater = false
        do {
            try await connect()
            connectsLater = true
        } catch {}
        return AfterRefusal(seeded: seeded, refreshToken: kept, connectsLater: connectsLater, signInSheets: presenter.presentCount)
    }

    /// Answers `/token` of a host with an error for as long as it is told to; everything else is `MCPOAuthStubProtocol`'s.
    private final class RefusingTokenServer: URLProtocol, @unchecked Sendable {
        private struct State {
            var answers: [String: (status: Int, error: String)] = [:]
            var refusals: [String: Int] = [:]
        }

        private static let state = OSAllocatedUnfairLock(initialState: State())

        static func refuse(host: String, with answer: (status: Int, error: String)?) { state.withLock { $0.answers[host] = answer } }
        static func refusals(host: String) -> Int { state.withLock { $0.refusals[host] ?? 0 } }

        override class func canInit(with request: URLRequest) -> Bool {
            guard let url = request.url, url.path == "/token", let host = url.host else { return false }
            return state.withLock { $0.answers[host] != nil }
        }

        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}

        override func startLoading() {
            guard let url = request.url, let host = url.host, let answer = Self.state.withLock({ state -> (status: Int, error: String)? in
                state.refusals[host, default: 0] += 1
                return state.answers[host]
            }) else {
                client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
                return
            }
            var headers = ["Content-Type": "application/json"]
            if answer.status == 429 { headers["Retry-After"] = "1" }
            let response = HTTPURLResponse(url: url, statusCode: answer.status, httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(#"{"error":"\#(answer.error)"}"#.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }
}
