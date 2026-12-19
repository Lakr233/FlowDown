@testable import FlowDown
import Foundation
import MCP
import os
import Storage
import Testing

struct MCPServiceScopeTests {
    @Test(arguments: [FlowDown.MCPError.connectionFailed, FlowDown.MCPError.invalidConfiguration])
    func `mcp errors expose human readable descriptions`(error: FlowDown.MCPError) {
        #expect(!(error.errorDescription ?? "").isEmpty)
    }

    @Test
    func `model context server display names prefer custom name then host then fallback`() {
        let named = ModelContextServer(name: "Team Tools", endpoint: "https://example.com/mcp")
        let hostOnly = ModelContextServer(endpoint: "https://example.com/mcp")
        let invalid = ModelContextServer(endpoint: "not a valid url")
        #expect(named.displayName == "Team Tools" && named.decoratedDisplayName == "Team Tools • @example.com")
        #expect(hostOnly.displayName == "example.com" && hostOnly.decoratedDisplayName == "@example.com")
        #expect(!invalid.displayName.isEmpty && invalid.displayName == invalid.decoratedDisplayName)
    }
}

@Suite(.serialized, .globalAppState)
struct MCPConnectionLifecycleTests {
    @Test(.timeLimit(.minutes(1)))
    func connectInitializeRejected_disconnectsTransport() async throws {
        let (clientTransport, serverTransport) = await InMemoryTransport.createConnectedPair()
        try await serverTransport.connect()
        let peerClosed = OSAllocatedUnfairLock(initialState: false)
        let serverMessages = await serverTransport.receive()
        let server = Task {
            do {
                for try await data in serverMessages {
                    guard let req = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let id = req["id"] else { continue }
                    let reply: [String: Any] = ["jsonrpc": "2.0", "id": id, "error": ["code": -32603, "message": "initialize rejected"] as [String: Any]]
                    try await serverTransport.send(JSONSerialization.data(withJSONObject: reply))
                }
            } catch {}
            peerClosed.withLock { $0 = true }
        }
        defer { server.cancel() }

        let connection = MCPConnection(config: ModelContextServer(name: "Rejecting MCP", endpoint: "https://rejecting.example.com/mcp"), transportFactory: { _ in clientTransport })
        await #expect(throws: (any Error).self) { try await connection.connect() }
        #expect(!connection.isConnected)
        #expect(await MCPTest.eventually { peerClosed.withLock { $0 } })
    }

    @Test
    func testConnectionToolListingFails_disconnectsConnection() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        let endpoint = "https://listing-failure.example.com/mcp"
        let spy = MCPTestSpy(listToolError: FlowDown.MCPError.connectionFailed)
        let fixture = MCPServiceFixture(routes: [endpoint: [spy]])
        defer { fixture.tearDown() }

        let server = fixture.createServer(name: "Listing Failure MCP", endpoint: endpoint, isEnabled: false)
        await #expect(throws: (any Error).self) { _ = try await MCPTest.testConnection(server.id) }
        #expect(spy.connectCount == 1 && spy.disconnectCount == 1)
        #expect(await !MCPTest.isCommitted(server.id))
    }
}

@Suite(.serialized, .globalAppState)
struct MCPServiceConnectionTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    @Test
    func `testConnection uses injected connection factory and prepareForConversation shares one flight`() async throws {
        let unitSpy = MCPTestSpy(toolNames: ["search", "fetch"])
        let unitFixture = MCPServiceFixture(routes: ["https://example.com/mcp": [unitSpy]])
        defer { unitFixture.tearDown() }
        let unitServer = unitFixture.createServer(name: "Unit MCP", endpoint: "https://example.com/mcp", isEnabled: false)
        #expect(try await MCPTest.testConnection(unitServer.id) == "Unit MCP: search, Unit MCP: fetch")
        #expect(unitSpy.connectCount == 1)

        let prepareSpy = MCPTestSpy(toolNames: ["ping"])
        let prepareFixture = MCPServiceFixture(routes: ["https://prepare.example.com/mcp": [prepareSpy]])
        defer { prepareFixture.tearDown() }
        let prepareServer = prepareFixture.createServer(name: "Prepare MCP", endpoint: "https://prepare.example.com/mcp", isEnabled: true)
        await prepareFixture.service.prepareForConversation()
        #expect(await MCPTest.isCommitted(prepareServer.id))
        #expect(prepareSpy.connectCount == 1)
    }

    @Test
    func `hung server times out without blocking prepare and late commit is dropped when disabled`() async throws {
        let originalTimeout = MCPService.conversationWaitTimeout
        MCPService.conversationWaitTimeout = .milliseconds(200)
        let hung = MCPTestSpy(gated: true)
        let hungFixture = MCPServiceFixture(routes: ["https://hung.example.com/mcp": [hung]])
        defer {
            MCPService.conversationWaitTimeout = originalTimeout
            hungFixture.tearDown()
            hung.open()
        }
        let hungServer = hungFixture.createServer(name: "Hung MCP", endpoint: "https://hung.example.com/mcp", isEnabled: true)
        let clock = ContinuousClock()
        let start = clock.now
        let errors = await hungFixture.service.prepareForConversation()
        #expect(clock.now - start < .seconds(10) && errors.contains { $0 is AwaitCancellableError })
        #expect(await !MCPTest.isCommitted(hungServer.id))

        let gated = MCPTestSpy(gated: true)
        let lateFixture = MCPServiceFixture(routes: ["https://late.example.com/mcp": [gated]])
        defer { lateFixture.tearDown() }
        let lateServer = lateFixture.createServer(name: "Late MCP", endpoint: "https://late.example.com/mcp", isEnabled: true)
        #expect(await MCPTest.eventually { gated.connectStarted })
        lateFixture.service.setEnabled(false, for: lateServer.id)
        #expect(await MCPTest.eventually { await !MCPTest.isCommitted(lateServer.id) })
        gated.open()
        #expect(await MCPTest.eventually { gated.disconnectCount >= 1 })
        #expect(await !MCPTest.isCommitted(lateServer.id))
    }
}

@Suite(.serialized, .globalAppState)
struct MCPServiceSessionRecoveryTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    private func runRecovery(
        endpoint: String,
        connections: [MCPTestSpy],
        verify: (MCPServiceFixture, ModelContextServer) async throws -> Void,
    ) async throws {
        let fixture = MCPServiceFixture(routes: [endpoint: connections])
        let server = fixture.createServer(name: "Session Recovery MCP", endpoint: endpoint, isEnabled: true)
        defer { fixture.tearDown() }

        await fixture.service.prepareForConversation()
        #expect(await MCPTest.isRegistered(connections[0], for: server.id))
        #expect(connections[0].connectCount == 1)
        #expect(await MainActor.run { fixture.service.cachedToolInfos(for: server.id) != nil })
        await #expect(throws: (any Error).self) { _ = try await fixture.service.callTool(name: "lookup", from: server.id) }
        try await verify(fixture, server)
    }

    @Test
    func callToolSessionExpired_replacesDeadConnection() async throws {
        let dead = MCPTestSpy(toolNames: ["lookup"], pingError: MCP.MCPError.internalError("Bad request"), callToolError: MCP.MCPError.internalError("Session expired"))
        let fresh = MCPTestSpy(toolNames: ["lookup"])
        try await runRecovery(endpoint: "https://expired-session.example.com/mcp", connections: [dead, fresh]) { fixture, server in
            #expect(dead.pingCount == 1)
            #expect(await MCPTest.eventually { await MCPTest.isRegistered(fresh, for: server.id) })
            #expect(fresh.connectCount == 1 && dead.disconnectCount == 1)
            #expect(await MCPTest.eventually { fixture.status(of: server.id) == .connected })
        }
    }

    @Test
    func callToolSessionLostAndReconnectFails_keepsDeadConnectionAndTools() async throws {
        let dead = MCPTestSpy(toolNames: ["lookup"], pingError: MCP.MCPError.internalError("Bad request"), callToolError: MCP.MCPError.internalError("Bad request"))
        let unreachable = MCPTestSpy(toolNames: ["lookup"], connectError: URLError(.cannotConnectToHost))
        try await runRecovery(endpoint: "https://reconnect-failure.example.com/mcp", connections: [dead, unreachable]) { fixture, server in
            #expect(await MCPTest.eventually { unreachable.connectCount == 1 })
            #expect(await MCPTest.eventually { fixture.status(of: server.id) == .disconnected })
            #expect(await MCPTest.isRegistered(dead, for: server.id))
            #expect(dead.disconnectCount == 0)
            #expect(await fixture.service.getAllTools().contains { $0.serverID == server.id && $0.name == "lookup" })
        }
    }

    @Test
    func callToolPingTimesOut_keepsConnectionWithoutReconnecting() async throws {
        let endpoint = "https://silent-session.example.com/mcp"
        let silent = MCPTestSpy(toolNames: ["lookup"], pingError: AwaitCancellableError.timedOut, callToolError: URLError(.timedOut))
        try await runRecovery(endpoint: endpoint, connections: [silent]) { fixture, server in
            #expect(silent.pingCount == 1 && fixture.status(of: server.id) == .connected && fixture.factoryCalls(for: endpoint) == 1)
            #expect(await MCPTest.isRegistered(silent, for: server.id))
            #expect(silent.disconnectCount == 0)
        }
    }

    @Test
    func callToolErrorWithLiveSession_keepsConnectionAndTools() async throws {
        let endpoint = "https://live-session.example.com/mcp"
        let spy = MCPTestSpy(toolNames: ["lookup"], callToolError: MCP.MCPError.invalidParams("missing query"))
        try await runRecovery(endpoint: endpoint, connections: [spy]) { fixture, server in
            #expect(spy.pingCount == 1 && spy.disconnectCount == 0 && spy.connectCount == 1 && fixture.factoryCalls(for: endpoint) == 1)
            #expect(await MainActor.run { fixture.service.connections[server.id] != nil && fixture.service.cachedToolInfos(for: server.id) != nil })
        }
    }
}
