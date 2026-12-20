import Foundation
import MCP
import os
import Storage

protocol MCPConnectionControlling: AnyObject, Sendable {
    var isConnected: Bool { get }
    func connect() async throws
    func disconnect()
    func ping() async throws
    func listToolInfos(serverID: ModelContextServer.ID, serverName: String) async throws -> [MCPToolInfo]
    func callTool(name: String, arguments: [String: Value]?) async throws -> (content: [Tool.Content], isError: Bool?)
}

extension MCPConnectionControlling {
    func ping() async throws {}
}

final class MCPConnection: MCPConnectionControlling, @unchecked Sendable {
    typealias TransportFactory = @Sendable (ModelContextServer) throws -> any MCP.Transport

    private let config: ModelContextServer
    private let transportFactory: TransportFactory
    private let clientLock = OSAllocatedUnfairLock<MCP.Client?>(initialState: nil)
    private var client: MCP.Client? { clientLock.withLock { $0 } }
    var isConnected: Bool { client != nil }

    init(config: ModelContextServer, transportFactory: @escaping TransportFactory = { try $0.createTransport() }) {
        self.config = config
        self.transportFactory = transportFactory
    }

    func connect() async throws {
        guard client == nil else { return }
        let newClient = MCP.Client(name: Bundle.main.bundleIdentifier ?? "flowdown.ai", version: AnchorVersion.version)
        let transport = try transportFactory(config)
        Logger.network.infoFile("connecting client for server: \(config.id)")
        do {
            try await newClient.connect(transport: transport)
        } catch {
            // Stop the transport's retry stream if initialize fails.
            await newClient.disconnect()
            throw error
        }
        let raced: MCP.Client? = clientLock.withLock { current in
            guard current == nil else { return newClient }
            current = newClient
            return nil
        }
        if let raced { Task.detached { await raced.disconnect() } }
    }

    func disconnect() {
        guard let existing = clientLock.withLock({ current -> MCP.Client? in
            defer { current = nil }
            return current
        }) else { return }
        Logger.network.infoFile("disconnecting client for server: \(config.id)")
        Task.detached { await existing.disconnect() }
    }

    func ping() async throws { try await requireClient().ping() }

    func listToolInfos(serverID: ModelContextServer.ID, serverName: String) async throws -> [MCPToolInfo] {
        try await requireClient().listTools().tools.map { MCPToolInfo(tool: $0, serverID: serverID, serverName: serverName) }
    }

    func callTool(name: String, arguments: [String: Value]?) async throws -> (content: [Tool.Content], isError: Bool?) {
        let client = try requireClient()
        // Explicit RequestContext overload lets cancellation abandon the wait and send cancelRequest.
        let context: RequestContext<CallTool.Result> = try await client.callTool(name: name, arguments: arguments)
        let result = try await awaitCancellable { try await context.value } onAbandon: {
            Task { try? await client.cancelRequest(context.requestID, reason: "User cancelled") }
        }
        return (content: result.content, isError: result.isError)
    }

    private func requireClient() throws -> MCP.Client {
        guard let client else { throw MCPError.connectionFailed }
        return client
    }
}

/// Per-device MCP server enabled states stored in UserDefaults (never iCloud-synced).
final class MCPServerDeviceEnabledStore: @unchecked Sendable {
    static let defaultKey = "MCP.Server.EnabledByID"
    private let defaults: UserDefaults
    private let key: String
    private let lock = OSAllocatedUnfairLock()

    init(defaults: UserDefaults = .standard, key: String = MCPServerDeviceEnabledStore.defaultKey) {
        self.defaults = defaults
        self.key = key
    }

    func isEnabled(for serverID: ModelContextServer.ID) -> Bool { storedState(for: serverID) ?? false }
    func storedState(for serverID: ModelContextServer.ID) -> Bool? { lock.withLock { loadLocked()[serverID] } }
    func enabledServerIDs() -> Set<ModelContextServer.ID> { lock.withLock { Set(loadLocked().compactMap { $0.value ? $0.key : nil }) } }
    func remove(serverID: ModelContextServer.ID) { mutate { $0.removeValue(forKey: serverID) != nil } }

    func removeMatching(lowercasedIDs: Set<String>) {
        guard !lowercasedIDs.isEmpty else { return }
        mutate { states in
            let filtered = states.filter { !lowercasedIDs.contains($0.key.lowercased()) }
            guard filtered.count != states.count else { return false }
            states = filtered
            return true
        }
    }

    func setEnabled(_ isEnabled: Bool, for serverID: ModelContextServer.ID) {
        mutate { states in
            states[serverID] = isEnabled
            return true
        }
    }

    func purge(keeping validIDs: Set<ModelContextServer.ID>) {
        mutate { states in
            let filtered = states.filter { validIDs.contains($0.key) }
            guard filtered.count != states.count else { return false }
            states = filtered
            return true
        }
    }

    func purge(keepingLowercasedIDs validLowerIDs: Set<String>) {
        mutate { states in
            let filtered = states.filter { validLowerIDs.contains($0.key.lowercased()) }
            guard filtered.count != states.count else { return false }
            states = filtered
            return true
        }
    }

    private func mutate(_ body: (inout [ModelContextServer.ID: Bool]) -> Bool) {
        lock.withLock {
            var states = loadLocked()
            guard body(&states) else { return }
            if states.isEmpty { defaults.removeObject(forKey: key) } else { defaults.set(states, forKey: key) }
        }
    }

    private func loadLocked() -> [ModelContextServer.ID: Bool] {
        (defaults.dictionary(forKey: key) ?? [:]).compactMapValues { $0 as? Bool }
    }
}
