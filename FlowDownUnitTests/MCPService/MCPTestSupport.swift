@testable import FlowDown
import Foundation
import MCP
import os
import Storage
import Testing

enum MCPTest {
    static func eventually(deadline: Duration = .seconds(10), _ condition: @escaping () async -> Bool) async -> Bool {
        let clock = ContinuousClock()
        let start = clock.now
        while clock.now - start < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return await condition()
    }

    static func testConnection(_ serverID: ModelContextServer.ID, service: MCPService = .shared) async throws -> String {
        try await withCheckedThrowingContinuation { cont in service.testConnection(serverID: serverID) { cont.resume(with: $0) } }
    }

    static func isCommitted(_ serverID: ModelContextServer.ID, in service: MCPService = .shared) async -> Bool {
        await MainActor.run { service.connections[serverID] != nil }
    }

    static func isRegistered(_ connection: any MCPConnectionControlling, for serverID: ModelContextServer.ID, in service: MCPService = .shared) async -> Bool {
        await MainActor.run { service.connections[serverID] === connection }
    }
}

final class MCPTestSpy: MCPConnectionControlling, @unchecked Sendable {
    private let toolNames: [String]
    private let toolDescriptions: [String: String]
    private let connectError, listToolError, pingError, callToolError: Error?
    private let gate: CancellableWaiter<Void>?
    private let state = OSAllocatedUnfairLock(initialState: (started: false, connected: false, connects: 0, disconnects: 0, pings: 0))

    init(
        toolNames: [String] = [], toolDescriptions: [String: String] = [:],
        connectError: Error? = nil, listToolError: Error? = nil, pingError: Error? = nil, callToolError: Error? = nil, gated: Bool = false,
    ) {
        self.toolNames = toolNames
        self.toolDescriptions = toolDescriptions
        self.connectError = connectError
        self.listToolError = listToolError
        self.pingError = pingError
        self.callToolError = callToolError
        gate = gated ? CancellableWaiter<Void>() : nil
    }

    var connectStarted: Bool { state.withLock { $0.started } }
    var connectCount: Int { state.withLock { $0.connects } }
    var disconnectCount: Int { state.withLock { $0.disconnects } }
    var pingCount: Int { state.withLock { $0.pings } }
    var isConnected: Bool { state.withLock { $0.connected } }
    func open() { gate?.complete(with: .success(())) }

    func connect() async throws {
        state.withLock { $0.started = true }
        if let gate { try await gate.value() }
        state.withLock {
            $0.connects += 1
            if connectError == nil { $0.connected = true }
        }
        if let connectError { throw connectError }
    }

    func disconnect() {
        state.withLock {
            $0.connected = false
            $0.disconnects += 1
        }
    }

    func ping() async throws {
        state.withLock { $0.pings += 1 }
        if let pingError { throw pingError }
    }

    func listToolInfos(serverID: ModelContextServer.ID, serverName: String) async throws -> [MCPToolInfo] {
        if let listToolError { throw listToolError }
        return toolNames.map { MCPToolInfo(name: $0, description: toolDescriptions[$0], serverID: serverID, serverName: serverName) }
    }

    func callTool(name _: String, arguments _: [String: Value]?) async throws -> (content: [Tool.Content], isError: Bool?) {
        if let callToolError { throw callToolError }
        return ([], nil)
    }
}

final class MCPServiceFixture: @unchecked Sendable {
    let service: MCPService
    private let originalFactory: MCPService.ConnectionFactory
    private let state: OSAllocatedUnfairLock<(factories: [String: @Sendable () -> any MCPConnectionControlling], calls: [String: Int])>
    private let createdIDs = OSAllocatedUnfairLock(initialState: [ModelContextServer.ID]())

    convenience init(service: MCPService = .shared, routes initial: [String: [any MCPConnectionControlling]] = [:]) {
        let factories = initial.compactMapValues { list -> (@Sendable () -> any MCPConnectionControlling)? in
            guard !list.isEmpty else { return nil }
            let cursor = OSAllocatedUnfairLock(initialState: 0)
            return {
                let index = cursor.withLock { count -> Int in
                    defer { count += 1 }
                    return count
                }
                return list[min(index, list.count - 1)]
            }
        }
        self.init(service: service, factories: factories)
    }

    init(service: MCPService = .shared, factories: [String: @Sendable () -> any MCPConnectionControlling]) {
        let state = OSAllocatedUnfairLock(initialState: (factories: factories, calls: [String: Int]()))
        self.state = state
        self.service = service
        let original = service.connectionFactory
        originalFactory = original
        service.connectionFactory = { server in
            let factory: (@Sendable () -> any MCPConnectionControlling)? = state.withLock { current in
                guard let make = current.factories[server.endpoint] else { return nil }
                current.calls[server.endpoint, default: 0] += 1
                return make
            }
            return factory?() ?? original(server)
        }
    }

    func factoryCalls(for endpoint: String) -> Int { state.withLock { $0.calls[endpoint] ?? 0 } }
    func status(of serverID: ModelContextServer.ID) -> ModelContextServer.ConnectionStatus? { service.server(with: serverID)?.connectionStatus }

    @discardableResult
    func createServer(name: String, endpoint: String, isEnabled: Bool? = nil) -> ModelContextServer {
        let server = service.create {
            $0.update(\.name, to: name)
            $0.update(\.endpoint, to: endpoint)
            if let isEnabled { $0.update(\.isEnabled, to: isEnabled) }
        }
        createdIDs.withLock { $0.append(server.id) }
        return server
    }

    /// Simulates a server synced from another device by writing its `.fdmcp` file directly into the active 6.0 data
    /// area without mutating this device's local enabled store, then reloading `MCPService`.
    @discardableResult
    func insertSyncedServer(name: String, endpoint: String, isEnabled: Bool) async throws -> ModelContextServer {
        let server = ModelContextServer(name: name, endpoint: endpoint, isEnabled: isEnabled)
        let area = try #require(SmallFilesCoordinator.shared.activeArea ?? FDConvDataArea.activeArea)
        let file = MCPServerFile(server: server, stripSecrets: true)
        let url = SmallFileKind.mcp.fileURL(in: area, id: server.id)
        try await DataAreaQueue.smallFiles(.mcp).perform {
            try DataAreaFiles.writeSmallFile(try file.encode(), to: url)
        }
        await SmallFilesCoordinator.shared.reloadNow(kinds: [.mcp])
        createdIDs.withLock { $0.append(server.id) }
        return service.server(with: server.id) ?? server
    }

    func tearDown() {
        let ids = createdIDs.withLock { ids -> [ModelContextServer.ID] in
            defer { ids.removeAll() }
            return ids
        }
        for id in ids { service.enabledStore.remove(serverID: id) }
        for id in ids { service.remove(id) }
        service.connectionFactory = originalFactory
    }
}
