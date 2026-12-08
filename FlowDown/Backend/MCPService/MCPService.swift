//
//  MCPService.swift
//  FlowDown
//
//  Created by LiBr on 6/29/25.
//

import Combine
import Foundation
import MCP
import Storage

class MCPService: NSObject {
    static let shared = MCPService()
    typealias ConnectionFactory = (ModelContextServer) -> any MCPConnectionControlling

    // MARK: - Properties

    let servers: CurrentValueSubject<[ModelContextServer], Never> = .init([])
    /// Server IDs currently enabled on this device.
    let enabledServerIDs: CurrentValueSubject<Set<ModelContextServer.ID>, Never> = .init([])
    /// Per-device enabled state stored in `UserDefaults` and never synced.
    /// Mutable so tests can swap in an isolated store; production never writes it.
    var enabledStore: MCPServerDeviceEnabledStore = .init() {
        didSet {
            syncEnabledStateFromStore()
        }
    }
    private var cancellables = Set<AnyCancellable>()
    /// Sign-in state, tokens and clients. Mutable so tests can swap in an
    /// in-memory store and a stub browser; production never writes it.
    var oauth: MCPOAuthManager = .shared
    lazy var connectionFactory: ConnectionFactory = { [unowned self] server in
        let oauth = self.oauth
        return MCPConnection(config: server) { try $0.createTransport(oauth: oauth) }
    }

    /// How long conversation setup waits for a single server before giving up
    /// on it. The underlying connect/listTools calls do not honor cooperative
    /// cancellation, so the wait is abandoned rather than the work cancelled.
    /// Mutable so tests can shrink it; production code never writes it.
    static var conversationWaitTimeout: Duration = .seconds(15)

    // MARK: - Connection State (MainActor-owned)

    // Every mutation of the connection dictionaries happens on the main actor:
    // it is the single owner that serializes background sync, conversation
    // prepare, connection tests and UI edits. Network waits never run on it —
    // only the bookkeeping around them.
    @MainActor private(set) var connections: [ModelContextServer.ID: any MCPConnectionControlling] = [:]
    @MainActor private var connectionFlights: [ModelContextServer.ID: ConnectionFlight] = [:]
    @MainActor private var connectionGeneration: [ModelContextServer.ID: Int] = [:]
    @MainActor private var toolInfoCache: [ModelContextServer.ID: [MCPToolInfo]] = [:]

    @MainActor
    private struct ConnectionFlight {
        let generation: Int
        let fingerprint: String
        let task: Task<(any MCPConnectionControlling)?, Never>
    }

    // MARK: - Initialization

    override private init() {
        super.init()
        for server in sdb.modelContextServerList() {
            updateServerStatus(server.id, status: .disconnected)
        }
        updateFromDatabase()
        purgeOrphanedAuthorization()
        purgeOrphanedEnabledStates()
        setupServerSync()

        NotificationCenter.default.publisher(for: SyncEngine.ModelContextServerChanged)
            .debounce(for: .seconds(2), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                logger.infoFile("Recived SyncEngine.ModelContextServerChanged")
                self?.updateFromDatabase()
                self?.purgeOrphanedAuthorization()
                self?.purgeOrphanedEnabledStates()
            }
            .store(in: &cancellables)
    }

    // MARK: - Setup

    private func setupServerSync() {
        servers
            .combineLatest(enabledServerIDs)
            .map { servers, enabledIDs in
                servers.filter { enabledIDs.contains($0.id) }
            }
            .removeDuplicates()
            .ensureMainThread()
            .sink { [weak self] enabledServers in
                guard let self else { return }
                Task { @MainActor in
                    self.syncServerConnections(enabledServers)
                }
            }
            .store(in: &cancellables)
    }

    // MARK: - Device-Local Enabled State

    func isEnabled(for serverID: ModelContextServer.ID) -> Bool {
        enabledStore.isEnabled(for: serverID)
    }

    var hasEnabledServers: Bool {
        let enabled = enabledStore.enabledServerIDs()
        return servers.value.contains { enabled.contains($0.id) }
    }

    func setEnabled(_ isEnabled: Bool, for serverID: ModelContextServer.ID) {
        enabledStore.setEnabled(isEnabled, for: serverID)
        syncEnabledStateFromStore()
    }

    func purgeOrphanedEnabledStates() {
        let known = Set(sdb.modelContextServerList().map(\.id))
        enabledStore.purge(keeping: known)
        syncEnabledStateFromStore()
    }

    private func removeEnabledState(for serverID: ModelContextServer.ID) {
        enabledStore.remove(serverID: serverID)
        syncEnabledStateFromStore()
    }

    private func syncEnabledStateFromStore() {
        let current = enabledStore.enabledServerIDs()
        if enabledServerIDs.value != current {
            enabledServerIDs.send(current)
        }
    }

    // MARK: - Public Methods

    /// Connects every enabled server that is not connected yet — including
    /// ones that never connected before — and waits a bounded time for each.
    /// Servers that exceed the timeout keep connecting in the background and
    /// commit their connection for the next round; this call just stops
    /// waiting for them.
    @discardableResult
    func prepareForConversation(progress: (@Sendable (String) -> Void)? = nil) async -> [Swift.Error] {
        let targets = servers.value.filter { isEnabled(for: $0.id) }
        guard !targets.isEmpty else { return [] }
        let total = targets.count

        var errors: [Swift.Error] = []
        var done = 0
        await withTaskGroup(of: (String, Swift.Error?).self) { group in
            for server in targets {
                group.addTask { [self] in
                    let name = server.displayName
                    do {
                        let alreadyConnected = await MainActor.run {
                            self.connections[server.id]?.isConnected ?? false
                        }
                        if alreadyConnected { return (name, nil) }
                        let flight = await MainActor.run { self.connectionTask(for: server) }
                        let connection = try await awaitCancellable(timeout: Self.conversationWaitTimeout) {
                            await flight.value
                        }
                        guard connection != nil else {
                            return (name, self.authorizationError(for: server) ?? MCPError.connectionFailed)
                        }
                        return (name, nil)
                    } catch {
                        return (name, error)
                    }
                }
            }
            for await (name, error) in group {
                done += 1
                if let error {
                    Logger.network.errorFile("failed to prepare server \(name): \(error.localizedDescription)")
                    errors.append(error)
                }
                progress?(String(localized: "Connecting to \(name) (\(done)/\(total))"))
            }
        }
        return errors
    }

    func insert(_ server: ModelContextServer) {
        sdb.modelContextServerPut(object: server)
        updateFromDatabase()
    }

    @MainActor
    @discardableResult
    func importServer(from data: Data) throws -> ModelContextServer {
        let server = try ModelContextServer.decodeCompatible(from: data)
        try Self.requireEndpoint(of: server, domain: "MCPImport")

        // Always treat imports as a new local object.
        server.update(\.deviceId, to: Storage.deviceId)
        server.update(\.objectId, to: UUID().uuidString)
        server.update(\.removed, to: false)

        let now = Date.now
        server.update(\.creation, to: now)
        server.update(\.modified, to: now)

        // Reset volatile connection state.
        server.update(\.lastConnected, to: nil)
        server.update(\.connectionStatus, to: .disconnected)

        setEnabled(server.isEnabled, for: server.id)
        insert(server)
        return server
    }

    func exportServerData(_ server: ModelContextServer) throws -> Data {
        try Self.requireEndpoint(of: server, domain: "MCPExport")

        let encoder = PropertyListEncoder()
        encoder.outputFormat = .xml
        let data = try encoder.encode(server)

        // Validate round-trip decodability (including legacy format support).
        _ = try ModelContextServer.decodeCompatible(from: data)
        return data
    }

    private static func requireEndpoint(of server: ModelContextServer, domain: String) throws {
        if server.endpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw NSError(
                domain: domain,
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Invalid MCP server configuration: missing endpoint."],
            )
        }
    }

    func ensureOrReconnect(_ serverID: ModelContextServer.ID) {
        Task { @MainActor in
            guard self.isEnabled(for: serverID) else { return }
            if let connection = connections[serverID], connection.isConnected { return }
            guard let server = self.server(with: serverID) else { return }
            updateServerStatus(serverID, status: .disconnected)
            _ = connectionTask(for: server)
        }
    }

    /// Tests a server by building a fresh, throwaway connection — pending or
    /// established connections are torn down first so the test is real. Works
    /// for disabled servers too; the connection is only kept when the server
    /// is enabled and its configuration did not change during the test.
    func testConnection(
        serverID: ModelContextServer.ID,
        completion: @escaping (Result<String, Swift.Error>) -> Void,
    ) {
        Task {
            do {
                guard let server = self.server(with: serverID) else {
                    throw MCPError.invalidConfiguration
                }
                let generation = await MainActor.run {
                    self.dropConnection(for: serverID)
                    self.updateServerStatus(serverID, status: .disconnected)
                    return self.connectionGeneration[serverID, default: 0]
                }
                let connection = self.connectionFactory(server)
                do {
                    try await connection.connect()
                } catch {
                    throw self.authorizationError(for: server) ?? error
                }
                self.oauth.noteConnected(server)
                let toolInfos: [MCPToolInfo]
                do {
                    toolInfos = try await connection.listToolInfos(
                        serverID: serverID,
                        serverName: server.displayName,
                    )
                } catch {
                    // Nothing keeps this throwaway connection once the test
                    // fails, so close it rather than leak a live session.
                    connection.disconnect()
                    throw error
                }
                let fingerprint = Self.configFingerprint(server)
                await MainActor.run {
                    if let current = self.server(with: serverID),
                       self.isEnabled(for: serverID),
                       self.connectionGeneration[serverID, default: 0] == generation,
                       Self.configFingerprint(current) == fingerprint
                    {
                        self.commitConnection(connection, for: serverID)
                    } else {
                        connection.disconnect()
                    }
                    self.updateServerStatus(serverID, status: .connected)
                }
                let toolServerName = self.server(with: serverID)?.displayName
                let toolSummary = toolInfos.map { toolInfo in
                    if let toolServerName {
                        return "\(toolServerName): \(toolInfo.name)"
                    }
                    return toolInfo.name
                }.joined(separator: ", ")
                completion(.success(toolSummary))
            } catch {
                completion(.failure(error))
            }
        }
    }

    // MARK: - Private Connection Management

    @MainActor
    private func syncServerConnections(_ eligibleServers: [ModelContextServer]) {
        for server in eligibleServers {
            ensureOrReconnect(server.id)
        }

        let eligibleServerIds = Set(eligibleServers.map(\.id))
        for serverId in Set(connections.keys).union(connectionFlights.keys) {
            if !eligibleServerIds.contains(serverId) {
                dropConnection(for: serverId)
                updateServerStatus(serverId, status: .disconnected)
            }
        }
    }

    /// The single-flight entry: at most one connection attempt runs per
    /// server. Reuses a compatible in-flight attempt; a stale one (config
    /// changed) is dropped and replaced. The attempt commits its result on
    /// the main actor only when it is still the current flight for a still
    /// enabled, unchanged server — a late connection for a server that was
    /// disabled, removed or edited in the meantime is disconnected instead.
    @MainActor
    private func connectionTask(for server: ModelContextServer) -> Task<(any MCPConnectionControlling)?, Never> {
        let serverID = server.id
        let fingerprint = Self.configFingerprint(server)

        if let existing = connectionFlights[serverID] {
            if existing.fingerprint == fingerprint {
                return existing.task
            }
            invalidateFlight(for: serverID)
        }

        let generation = connectionGeneration[serverID, default: 0]
        updateServerStatus(serverID, status: .connecting)

        let task = Task<(any MCPConnectionControlling)?, Never> { [self] in
            let connection = connectionFactory(server)
            do {
                try await connection.connect()
                oauth.noteConnected(server)
            } catch {
                let error = authorizationError(for: server) ?? error
                Logger.network.errorFile("failed to connect to server \(serverID): \(error.localizedDescription)")
                await MainActor.run {
                    self.clearFlight(for: serverID, generation: generation)
                    if self.connections[serverID] == nil {
                        self.updateServerStatus(serverID, status: .disconnected)
                    }
                }
                return nil
            }

            // Tool discovery is part of bringing a server up, but a hung
            // listTools must not pin this flight forever; the cache just
            // stays empty and getAllTools retries later with its own bound.
            let discoveredTools: [MCPToolInfo]? = try? await awaitCancellable(timeout: Self.conversationWaitTimeout) {
                try await connection.listToolInfos(
                    serverID: serverID,
                    serverName: Self.toolListingName(for: server),
                )
            }

            return await MainActor.run {
                self.clearFlight(for: serverID, generation: generation)
                guard let current = self.server(with: serverID),
                      self.isEnabled(for: serverID),
                      self.connectionGeneration[serverID, default: 0] == generation,
                      Self.configFingerprint(current) == fingerprint
                else {
                    connection.disconnect()
                    return nil
                }
                self.commitConnection(connection, for: serverID)
                if let discoveredTools {
                    self.toolInfoCache[serverID] = discoveredTools
                    self.updateCapabilities(for: serverID, hasTools: !discoveredTools.isEmpty)
                }
                self.updateServerStatus(serverID, status: .connected)
                return connection
            }
        }

        connectionFlights[serverID] = .init(generation: generation, fingerprint: fingerprint, task: task)
        return task
    }

    /// Stores the connection, disconnecting any different one already there —
    /// concurrent commits (a test racing a background flight) must never leak
    /// the replaced client.
    @MainActor
    private func commitConnection(_ connection: any MCPConnectionControlling, for serverID: ModelContextServer.ID) {
        if let existing = connections[serverID], existing !== connection {
            existing.disconnect()
        }
        connections[serverID] = connection
    }

    /// Tears down whatever exists for the server: the live connection, the
    /// in-flight attempt (its late commit will fail the generation check),
    /// and the tool cache.
    @MainActor
    func dropConnection(for serverID: ModelContextServer.ID) {
        invalidateFlight(for: serverID)
        if let connection = connections.removeValue(forKey: serverID) {
            connection.disconnect()
        }
        toolInfoCache[serverID] = nil
    }

    /// Starts a fresh session for `connection` when a failed request left it
    /// dead. The SDK reports an expired session (HTTP 404, then 400 once it
    /// forgets the session id) the same way as a JSON-RPC error from a
    /// healthy one, so a ping tells them apart: only a connection that
    /// rejects the ping is replaced. A timeout or cancellation says nothing
    /// about the session and keeps it. The dead connection and its tools
    /// stay registered until the replacement commits, so the model's tools
    /// keep resolving: if the reconnect fails, later calls fail as ordinary
    /// tool errors and the next failure tries again. Returns the reconnect
    /// attempt, if one was started, for callers that want the new session
    /// right away.
    @discardableResult
    func replaceConnectionIfSessionLost(
        _ connection: any MCPConnectionControlling,
        for serverID: ModelContextServer.ID,
        after error: Swift.Error,
    ) async -> Task<(any MCPConnectionControlling)?, Never>? {
        guard !(error is CancellationError),
              !(error is AwaitCancellableError),
              !Task.isCancelled
        else { return nil }
        guard await Self.sessionRejectsPing(connection) else { return nil }
        let flight: Task<(any MCPConnectionControlling)?, Never>? = await MainActor.run {
            guard let current = self.connections[serverID], current === connection,
                  let server = self.server(with: serverID), self.isEnabled(for: serverID)
            else { return nil }
            Logger.network.errorFile("session for server \(serverID) stopped answering, reconnecting")
            return self.connectionTask(for: server)
        }
        guard let flight else { return nil }
        return Task<(any MCPConnectionControlling)?, Never> { [self] in
            let replacement = await flight.value
            if replacement == nil {
                await MainActor.run {
                    // A failed flight leaves the status alone while a
                    // connection is registered, and the dead one still is.
                    guard let current = self.connections[serverID], current === connection else { return }
                    self.updateServerStatus(serverID, status: .disconnected)
                }
            }
            return replacement
        }
    }

    /// True only when the server answered the ping with a failure. A ping
    /// that times out is inconclusive: a server that drops every packet
    /// would not take a reconnect either, so waiting for one only adds delay.
    private static func sessionRejectsPing(_ connection: any MCPConnectionControlling) async -> Bool {
        do {
            try await awaitCancellable(timeout: conversationWaitTimeout) {
                try await connection.ping()
            }
            return false
        } catch is AwaitCancellableError, is CancellationError {
            return false
        } catch MCP.MCPError.methodNotFound {
            // A server that does not implement ping still answered on this
            // session.
            return false
        } catch {
            return true
        }
    }

    @MainActor
    private func invalidateFlight(for serverID: ModelContextServer.ID) {
        connectionGeneration[serverID, default: 0] += 1
        connectionFlights[serverID] = nil
    }

    /// Removes the flight record, but only when it still belongs to the
    /// caller — never a newer attempt that replaced it.
    @MainActor
    private func clearFlight(for serverID: ModelContextServer.ID, generation: Int) {
        guard connectionFlights[serverID]?.generation == generation else { return }
        connectionFlights[serverID] = nil
    }

    /// The `serverName` convention used for tools exposed to the model: the
    /// endpoint host, falling back to the server id.
    static func toolListingName(for server: ModelContextServer) -> String {
        URL(string: server.endpoint)?.host ?? server.id
    }

    static func configFingerprint(_ server: ModelContextServer) -> String {
        [
            server.type.rawValue,
            server.endpoint,
            server.header,
            String(server.timeout),
        ].joined(separator: "\u{1F}")
    }

    private func updateServerStatus(_ serverId: ModelContextServer.ID, status: ModelContextServer.ConnectionStatus) {
        // Connection status is device-local; do not sync it.
        edit(identifier: serverId, skipSync: true) {
            $0.update(\.connectionStatus, to: status)
            if status == .connected {
                $0.update(\.lastConnected, to: .now)
            }
        }
    }

    private func updateCapabilities(for serverId: ModelContextServer.ID, hasTools: Bool) {
        // Capabilities are discovered per device; do not sync them.
        edit(identifier: serverId, skipSync: true) {
            $0.assign(\.capabilities, to: StringArrayCodable(hasTools ? ["tools"] : []))
        }
    }

    func listServerTools() async -> [MCPTool] {
        let toolInfos = await getAllTools()
        return toolInfos.map { MCPTool(toolInfo: $0, mcpService: self) }
    }

    @MainActor
    func cachedToolInfos(for serverID: ModelContextServer.ID) -> [MCPToolInfo]? {
        toolInfoCache[serverID]
    }

    @MainActor
    func storeToolInfos(_ infos: [MCPToolInfo], for serverID: ModelContextServer.ID) {
        toolInfoCache[serverID] = infos
    }

    // MARK: - Authorization

    /// The sign-in problem behind a failed connect, if the server's last
    /// answer was a 401 that stored tokens could not satisfy.
    func authorizationError(for server: ModelContextServer) -> MCPError? {
        let name = server.displayName
        switch oauth.state(for: server.id) {
        case .signInRequired: return .signInRequired(name)
        case .clientIDRequired: return .clientIDRequired(name)
        case .unsupported: return .authorizationUnsupported(name)
        case .none, .signedIn: return nil
        }
    }

    func authorizationState(for serverID: ModelContextServer.ID) -> MCPOAuthState {
        oauth.state(for: serverID)
    }

    var authorizationStates: AnyPublisher<[ModelContextServer.ID: MCPOAuthState], Never> {
        oauth.states.eraseToAnyPublisher()
    }

    /// Interactive sign-in: may register a client and shows the
    /// authorization page. Reconnects the server afterwards.
    func signIn(serverID: ModelContextServer.ID) async throws {
        guard let server = server(with: serverID) else { throw MCPError.invalidConfiguration }
        try await oauth.signIn(server: server)
        await reconnectAfterAuthorizationChange(serverID)
    }

    func signOut(serverID: ModelContextServer.ID) async {
        oauth.signOut(serverID: serverID)
        await reconnectAfterAuthorizationChange(serverID)
    }

    func setManualClient(serverID: ModelContextServer.ID, clientID: String, clientSecret: String?) {
        guard let server = server(with: serverID) else { return }
        oauth.setManualClient(server: server, clientID: clientID, clientSecret: clientSecret)
    }

    @MainActor
    private func reconnectAfterAuthorizationChange(_ serverID: ModelContextServer.ID) {
        dropConnection(for: serverID)
        updateServerStatus(serverID, status: .disconnected)
        if let server = server(with: serverID), isEnabled(for: serverID) {
            _ = connectionTask(for: server)
        }
    }

    func purgeOrphanedAuthorization() {
        let known = Set(sdb.modelContextServerList().map(\.id))
        let oauth = oauth
        Task.detached(priority: .utility) { oauth.purge(keeping: known) }
    }

    // MARK: - Database Methods

    func updateFromDatabase() {
        servers.send(sdb.modelContextServerList())
    }

    func create(block: Storage.ModelContextServerMakeInitDataBlock? = nil) -> ModelContextServer {
        let server = sdb.modelContextServerMake(block)
        // Enable newly created servers on this device by default (honoring an
        // explicit initial flag in `block`). Persist before publishing `servers`
        // so server sync observes the final local state once.
        setEnabled(server.isEnabled, for: server.id)
        updateFromDatabase()
        return server
    }

    func server(with identifier: ModelContextServer.ID?) -> ModelContextServer? {
        guard let identifier else { return nil }
        return sdb.modelContextServerWith(identifier)
    }

    func remove(_ identifier: ModelContextServer.ID) {
        defer { updateFromDatabase() }
        sdb.modelContextServerRemove(identifier: identifier)
        removeEnabledState(for: identifier)
        oauth.removeAll(for: identifier)
    }

    func edit(
        identifier: ModelContextServer.ID,
        skipSync: Bool = false,
        block: @escaping (inout ModelContextServer) -> Void
    ) {
        defer { updateFromDatabase() }
        let previous = sdb.modelContextServerWith(identifier)
        let before = previous.map(Self.configFingerprint)
        let endpointBefore = previous?.endpoint
        sdb.modelContextServerEdit(identifier: identifier, skipSync: skipSync, block)
        let current = sdb.modelContextServerWith(identifier)
        let after = current.map(Self.configFingerprint)
        if let endpointBefore, let endpointAfter = current?.endpoint, endpointBefore != endpointAfter {
            // Tokens and clients belong to the endpoint they were issued for.
            oauth.removeAll(for: identifier)
        }
        if before != after {
            // The stored config changed: the live connection and any in-flight
            // attempt were built against the old one and must not survive.
            // (Status-only writes keep the fingerprint and skip this.)
            Task { @MainActor in
                self.dropConnection(for: identifier)
                self.updateServerStatus(identifier, status: .disconnected)
            }
        }
    }
}
