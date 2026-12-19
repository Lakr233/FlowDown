import Combine
import Foundation
import MCP
import Storage

enum MCPError: Swift.Error, LocalizedError, Equatable {
    case connectionFailed, invalidConfiguration, signInRequired(String), clientIDRequired(String), authorizationUnsupported(String)
    case missingSecret(String)

    var errorDescription: String? {
        switch self {
        case .invalidConfiguration: String(localized: "Invalid configuration.")
        case .connectionFailed: String(localized: "Unable to connect to the MCP server. Please check your network or server status.")
        case let .signInRequired(name): String(localized: "\(name) needs you to sign in. Go to Settings > Tools > MCP Tools and tap Sign In for this server.")
        case let .clientIDRequired(name): String(localized: "\(name) needs you to sign in, but can't set it up automatically. Enter a Client ID from the ⋯ menu in this server's settings, then sign in.")
        case let .authorizationUnsupported(name): String(localized: "\(name) doesn't support sign-in. Fill in the Authorization field in this server's settings instead.")
        case let .missingSecret(message): message
        }
    }
}

extension ModelContextServer {
    var displayName: String {
        if !name.isEmpty { return name }
        if let host = URL(string: endpoint)?.host, !host.isEmpty { return host }
        return String(localized: "Unknown Server")
    }

    var decoratedDisplayName: String {
        guard let host = URL(string: endpoint)?.host, !host.isEmpty else { return displayName }
        return name.isEmpty ? "@\(host)" : "\(name) • @\(host)"
    }

    var decodedHeaders: [String: String]? {
        header.data(using: .utf8).flatMap { try? JSONDecoder().decode([String: String].self, from: $0) }
    }

    func createTransport(oauth: MCPOAuthManager? = nil) throws -> HTTPClientTransport {
        guard let url = URL(string: endpoint), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            throw MCPError.invalidConfiguration
        }
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = .init(timeout)
        config.timeoutIntervalForResource = .init(timeout)
        config.httpAdditionalHeaders = decodedHeaders
        oauth?.configureSession(config)
        return HTTPClientTransport(endpoint: url, configuration: config, authorizer: oauth?.makeAuthorizer(for: self))
    }
}

class MCPService {
    static let shared = MCPService()
    typealias ConnectionFactory = (ModelContextServer) -> any MCPConnectionControlling

    let servers = CurrentValueSubject<[ModelContextServer], Never>([])
    let enabledServerIDs = CurrentValueSubject<Set<ModelContextServer.ID>, Never>([])
    let secretStateChangedPublisher = PassthroughSubject<Void, Never>()
    let mcpDataArea = MCPDataAreaBox()
    var enabledStore = MCPServerDeviceEnabledStore() { didSet { syncEnabledStateFromStore() } }
    private var cancellables = Set<AnyCancellable>()
    var oauth: MCPOAuthManager = .shared
    lazy var connectionFactory: ConnectionFactory = { [unowned self] server in
        let oauth = self.oauth
        return MCPConnection(config: server) { try $0.createTransport(oauth: oauth) }
    }
    static var conversationWaitTimeout: Duration = .seconds(15)

    // Connection bookkeeping is MainActor-owned to serialize sync, prepare, tests, and edits; network I/O runs off-actor.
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

    private init() {
        if !usesDataAreaForMCP {
            for server in sdb.modelContextServerList() { updateServerStatus(server.id, status: .disconnected) }
        }
        refreshFromDatabase()

        servers.combineLatest(enabledServerIDs)
            .map { servers, enabledIDs in servers.filter { enabledIDs.contains($0.id) } }
            .removeDuplicates()
            .ensureMainThread()
            .sink { [weak self] _ in Task { @MainActor in self?.syncServerConnections() } }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: SyncEngine.ModelContextServerChanged)
            .debounce(for: .seconds(2), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                guard !ConversationSessionManager.usesConversationFile() else { return }
                logger.infoFile("Recived SyncEngine.ModelContextServerChanged")
                self?.refreshFromDatabase()
            }
            .store(in: &cancellables)
    }

    private func refreshFromDatabase() {
        updateFromDatabase()
        purgeOrphanedAuthorization()
        purgeOrphanedEnabledStates()
    }

    func isEnabled(for serverID: ModelContextServer.ID) -> Bool { enabledStore.isEnabled(for: serverID) }
    var hasEnabledServers: Bool {
        let enabled = enabledStore.enabledServerIDs()
        return servers.value.contains { enabled.contains($0.id) }
    }
    func setEnabled(_ isEnabled: Bool, for serverID: ModelContextServer.ID) {
        enabledStore.setEnabled(isEnabled, for: serverID)
        syncEnabledStateFromStore()
    }
    func purgeOrphanedEnabledStates() {
        if usesDataAreaForMCP {
            let area = dataAreaForMCP
            mcpDataArea.syncAreaIfNeeded(area)
            let readiness = mcpDataArea.purgeReadiness(forAreaPath: area?.rootURL.standardizedFileURL.path)
            guard readiness.canFullPurge else {
                enabledStore.removeMatching(lowercasedIDs: readiness.deletedLowerIds)
                syncEnabledStateFromStore()
                return
            }
            let keepLower = Set(allServersInDataArea().map { $0.id.lowercased() })
                .union(readiness.inFlightLocalDeleteLowerIds)
            enabledStore.purge(keepingLowercasedIDs: keepLower)
            syncEnabledStateFromStore()
            return
        }
        let known = Set(sdb.modelContextServerList().map(\.id))
        enabledStore.purge(keeping: known)
        syncEnabledStateFromStore()
    }
    func syncEnabledStateFromStore() {
        let current = enabledStore.enabledServerIDs()
        if enabledServerIDs.value != current { enabledServerIDs.send(current) }
    }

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
                        if let missing = self.missingSecretMessage(forServer: server.id) {
                            return (name, MCPError.missingSecret(missing))
                        }
                        let freshServer = self.server(with: server.id) ?? server
                        let flight: Task<(any MCPConnectionControlling)?, Never>? = await MainActor.run {
                            if self.connections[server.id]?.isConnected == true { return nil }
                            return self.connectionTask(for: freshServer)
                        }
                        guard let flight else { return (name, nil) }
                        let conn = try await awaitCancellable(timeout: Self.conversationWaitTimeout) { await flight.value }
                        return (name, conn != nil ? nil : (self.authorizationError(for: freshServer) ?? MCPError.connectionFailed))
                    } catch { return (name, error) }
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
        if usesDataAreaForMCP {
            saveServerInDataArea(server)
            return
        }
        sdb.modelContextServerPut(object: server)
        updateFromDatabase()
    }

    @MainActor
    @discardableResult
    func importServer(from data: Data) throws -> ModelContextServer {
        if usesDataAreaForMCP {
            if let area = dataAreaForMCP {
                if case let .readOnly(version) = area.access {
                    throw DataAreaError.readOnly(path: area.mcpURL.path, formatVersion: version)
                }
            } else if FDConvSession.rootState() != .opening {
                throw CocoaError(.fileWriteNoPermission)
            }
        }
        let server = try ModelContextServer.decodeCompatible(from: data)
        try Self.requireEndpoint(of: server, domain: "MCPImport")
        let now = Date.now
        server.update(\.deviceId, to: Storage.deviceId)
        server.update(\.objectId, to: UUID().uuidString)
        server.update(\.removed, to: false)
        server.update(\.creation, to: now)
        server.update(\.modified, to: now)
        server.update(\.lastConnected, to: nil)
        server.update(\.connectionStatus, to: .disconnected)
        setEnabled(server.isEnabled, for: server.id)
        insert(server)
        return server
    }

    func exportServerData(_ server: ModelContextServer) throws -> Data {
        let target = hydratedServerForExport(server)
        try Self.requireEndpoint(of: target, domain: "MCPExport")
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .xml
        let data = try encoder.encode(target)
        _ = try ModelContextServer.decodeCompatible(from: data)
        return data
    }

    private static func requireEndpoint(of server: ModelContextServer, domain: String) throws {
        guard server.endpoint.nilIfEmpty != nil else {
            throw NSError(domain: domain, code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid MCP server configuration: missing endpoint."])
        }
    }

    func ensureOrReconnect(_ serverID: ModelContextServer.ID) {
        Task { @MainActor in
            guard isEnabled(for: serverID), connections[serverID]?.isConnected != true, let server = server(with: serverID) else { return }
            updateServerStatus(serverID, status: .disconnected)
            _ = connectionTask(for: server)
        }
    }

    func testConnection(serverID: ModelContextServer.ID, completion: @escaping (Result<String, Swift.Error>) -> Void) {
        Task {
            do {
                guard let server = server(with: serverID) else { throw MCPError.invalidConfiguration }
                if let missing = missingSecretMessage(forServer: serverID) { throw MCPError.missingSecret(missing) }
                let generation = await MainActor.run {
                    self.disconnectAndReset(serverID)
                    return self.connectionGeneration[serverID, default: 0]
                }
                let connection = connectionFactory(server)
                try await connect(connection, to: server)
                let toolInfos: [MCPToolInfo]
                do {
                    toolInfos = try await connection.listToolInfos(serverID: serverID, serverName: server.displayName)
                } catch {
                    connection.disconnect()
                    throw error
                }
                let fingerprint = Self.configFingerprint(server)
                await MainActor.run {
                    _ = self.tryCommit(connection, for: serverID, generation: generation, fingerprint: fingerprint)
                    self.updateServerStatus(serverID, status: .connected)
                }
                let serverName = self.server(with: serverID)?.displayName
                completion(.success(toolInfos.map { info in serverName.map { "\($0): \(info.name)" } ?? info.name }.joined(separator: ", ")))
            } catch { completion(.failure(error)) }
        }
    }

    private func connect(_ connection: any MCPConnectionControlling, to server: ModelContextServer) async throws {
        do {
            try await connection.connect()
            oauth.noteConnected(server)
        } catch { throw authorizationError(for: server) ?? error }
    }

    @MainActor
    private func syncServerConnections() {
        let enabledIDs = enabledStore.enabledServerIDs()
        let eligibleServers = servers.value.filter { enabledIDs.contains($0.id) }
        for server in eligibleServers { ensureOrReconnect(server.id) }
        let eligibleIDs = Set(eligibleServers.map(\.id))
        for serverID in Set(connections.keys).union(connectionFlights.keys) where !eligibleIDs.contains(serverID) {
            disconnectAndReset(serverID)
        }
    }

    /// Single-flight connection attempt; reuses compatible in-flight work and drops late commits if config or state changed.
    @MainActor
    private func connectionTask(for server: ModelContextServer) -> Task<(any MCPConnectionControlling)?, Never> {
        let serverID = server.id
        if isMissingSecret(forServer: serverID) {
            updateServerStatus(serverID, status: .disconnected)
            return Task { nil }
        }
        let server = self.server(with: serverID) ?? server
        let fingerprint = Self.configFingerprint(server)
        if let existing = connectionFlights[serverID] {
            if existing.fingerprint == fingerprint { return existing.task }
            invalidateFlight(for: serverID)
        }
        let generation = connectionGeneration[serverID, default: 0]
        updateServerStatus(serverID, status: .connecting)
        let connection = connectionFactory(server)

        let task = Task<(any MCPConnectionControlling)?, Never> { [self] in
            do {
                try await connect(connection, to: server)
            } catch {
                Logger.network.errorFile("failed to connect to server \(serverID): \(error.localizedDescription)")
                await MainActor.run {
                    if self.connectionFlights[serverID]?.generation == generation { self.connectionFlights[serverID] = nil }
                    if self.connections[serverID] == nil { self.updateServerStatus(serverID, status: .disconnected) }
                }
                return nil
            }
            let discoveredTools: [MCPToolInfo]? = try? await awaitCancellable(timeout: Self.conversationWaitTimeout) {
                try await connection.listToolInfos(serverID: serverID, serverName: Self.toolListingName(for: server))
            }
            return await MainActor.run {
                if self.connectionFlights[serverID]?.generation == generation { self.connectionFlights[serverID] = nil }
                guard self.tryCommit(connection, for: serverID, generation: generation, fingerprint: fingerprint) else { return nil }
                if let discoveredTools {
                    self.toolInfoCache[serverID] = discoveredTools
                    self.edit(identifier: serverID, skipSync: true) {
                        $0.assign(\.capabilities, to: StringArrayCodable(discoveredTools.isEmpty ? [] : ["tools"]))
                    }
                }
                self.updateServerStatus(serverID, status: .connected)
                return connection
            }
        }
        connectionFlights[serverID] = .init(generation: generation, fingerprint: fingerprint, task: task)
        return task
    }

    @MainActor
    private func tryCommit(_ connection: any MCPConnectionControlling, for serverID: ModelContextServer.ID, generation: Int, fingerprint: String) -> Bool {
        guard let current = server(with: serverID), isEnabled(for: serverID),
              connectionGeneration[serverID, default: 0] == generation, Self.configFingerprint(current) == fingerprint
        else {
            if connections[serverID] !== connection { connection.disconnect() }
            return false
        }
        if let existing = connections[serverID], existing !== connection { existing.disconnect() }
        connections[serverID] = connection
        return true
    }

    @MainActor
    func disconnectAndReset(_ serverID: ModelContextServer.ID) {
        dropConnection(for: serverID)
        updateServerStatus(serverID, status: .disconnected)
    }
    @MainActor
    func dropConnection(for serverID: ModelContextServer.ID) {
        invalidateFlight(for: serverID)
        connections.removeValue(forKey: serverID)?.disconnect()
        toolInfoCache[serverID] = nil
    }
    @MainActor
    private func invalidateFlight(for serverID: ModelContextServer.ID) {
        connectionGeneration[serverID, default: 0] += 1
        connectionFlights[serverID] = nil
    }

    /// Replaces `connection` only when a ping confirms the session died (ignoring cancellations, timeouts, and methodNotFound).
    /// Keeps the dead connection registered until replacement commits so tools stay resolvable during recovery.
    @discardableResult
    func replaceConnectionIfSessionLost(
        _ connection: any MCPConnectionControlling,
        for serverID: ModelContextServer.ID,
        after error: Swift.Error,
    ) async -> Task<(any MCPConnectionControlling)?, Never>? {
        guard !(error is CancellationError), !(error is AwaitCancellableError), !Task.isCancelled else { return nil }
        guard await Self.sessionRejectsPing(connection) else { return nil }
        let flight: Task<(any MCPConnectionControlling)?, Never>? = await MainActor.run {
            guard self.connections[serverID] === connection, let server = self.server(with: serverID), self.isEnabled(for: serverID) else { return nil }
            Logger.network.errorFile("session for server \(serverID) stopped answering, reconnecting")
            return self.connectionTask(for: server)
        }
        guard let flight else { return nil }
        return Task<(any MCPConnectionControlling)?, Never> { [self] in
            let replacement = await flight.value
            if replacement == nil {
                await MainActor.run {
                    if self.connections[serverID] === connection { self.updateServerStatus(serverID, status: .disconnected) }
                }
            }
            return replacement
        }
    }

    private static func sessionRejectsPing(_ connection: any MCPConnectionControlling) async -> Bool {
        do {
            try await awaitCancellable(timeout: conversationWaitTimeout) { try await connection.ping() }
            return false
        } catch is AwaitCancellableError, is CancellationError, MCP.MCPError.methodNotFound { return false }
        catch { return true }
    }

    static func toolListingName(for server: ModelContextServer) -> String { URL(string: server.endpoint)?.host ?? server.id }
    static func configFingerprint(_ server: ModelContextServer) -> String {
        [server.type.rawValue, server.endpoint, server.header, String(server.timeout)].joined(separator: "\u{1F}")
    }

    private func updateServerStatus(_ serverId: ModelContextServer.ID, status: ModelContextServer.ConnectionStatus) {
        edit(identifier: serverId, skipSync: true) {
            $0.update(\.connectionStatus, to: status)
            if status == .connected { $0.update(\.lastConnected, to: .now) }
        }
    }

    func listServerTools() async -> [MCPTool] { await getAllTools().map { MCPTool(toolInfo: $0, mcpService: self) } }
    @MainActor func cachedToolInfos(for serverID: ModelContextServer.ID) -> [MCPToolInfo]? { toolInfoCache[serverID] }

    func callTool(name: String, arguments: [String: Value]? = nil, from clientName: String) async throws -> (content: [Tool.Content], isError: Bool?) {
        let connection = await MainActor.run { connections[clientName] }
        guard let connection, connection.isConnected else { throw MCPError.connectionFailed }
        do {
            return try await connection.callTool(name: name, arguments: arguments)
        } catch {
            if let reconnect = await replaceConnectionIfSessionLost(connection, for: clientName, after: error) {
                _ = try? await awaitCancellable(timeout: Self.conversationWaitTimeout) { await reconnect.value }
            }
            throw error
        }
    }

    func getAllTools() async -> [MCPToolInfo] {
        let snapshot: [(id: ModelContextServer.ID, connection: any MCPConnectionControlling)] = await MainActor.run {
            connections.compactMap { id, conn in server(with: id) != nil && isEnabled(for: id) && conn.isConnected ? (id, conn) : nil }
        }
        var allTools: [MCPToolInfo] = []
        for (serverID, connection) in snapshot {
            if let cached = await MainActor.run(body: { toolInfoCache[serverID] }) {
                allTools.append(contentsOf: cached)
                continue
            }
            guard let server = server(with: serverID) else { continue }
            do {
                let toolInfos = try await awaitCancellable(timeout: Self.conversationWaitTimeout) {
                    try await connection.listToolInfos(serverID: serverID, serverName: Self.toolListingName(for: server))
                }
                await MainActor.run { self.toolInfoCache[serverID] = toolInfos }
                allTools.append(contentsOf: toolInfos)
            } catch {
                Logger.network.errorFile("failed to acquire tools from \(serverID): \(error.localizedDescription)")
                await replaceConnectionIfSessionLost(connection, for: serverID, after: error)
            }
        }
        return Self.sortedForListing(allTools)
    }

    /// Deterministic ordering for prompt-cache stability across launches.
    static func sortedForListing(_ tools: [MCPToolInfo]) -> [MCPToolInfo] {
        tools.enumerated().sorted { lhs, rhs in
            let l = (lhs.element.serverName, lhs.element.serverID, lhs.element.name)
            let r = (rhs.element.serverName, rhs.element.serverID, rhs.element.name)
            return l != r ? l < r : lhs.offset < rhs.offset
        }.map(\.element)
    }

    func authorizationError(for server: ModelContextServer) -> MCPError? {
        switch oauth.state(for: server.id) {
        case .signInRequired: .signInRequired(server.displayName)
        case .clientIDRequired: .clientIDRequired(server.displayName)
        case .unsupported: .authorizationUnsupported(server.displayName)
        case .none, .signedIn: nil
        }
    }
    func authorizationState(for serverID: ModelContextServer.ID) -> MCPOAuthState { oauth.state(for: serverID) }
    var authorizationStates: AnyPublisher<[ModelContextServer.ID: MCPOAuthState], Never> { oauth.states.eraseToAnyPublisher() }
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
        disconnectAndReset(serverID)
        if let server = server(with: serverID), isEnabled(for: serverID) { _ = connectionTask(for: server) }
    }
    func purgeOrphanedAuthorization() {
        let oauth = oauth
        if usesDataAreaForMCP {
            let area = dataAreaForMCP
            mcpDataArea.syncAreaIfNeeded(area)
            let areaPath = area?.rootURL.standardizedFileURL.path
            let readiness = mcpDataArea.purgeReadiness(forAreaPath: areaPath)
            guard readiness.canFullPurge, let areaPath else {
                let deletedLowerIds = readiness.deletedLowerIds
                guard !deletedLowerIds.isEmpty else { return }
                Task.detached(priority: .utility) {
                    for storedID in oauth.store.storedServerIDs() where deletedLowerIds.contains(storedID.lowercased()) {
                        oauth.removeAll(for: storedID)
                    }
                }
                return
            }
            let knownLower = Set(allServersInDataArea().map { $0.id.lowercased() })
            let box = mcpDataArea
            Task.detached(priority: .utility) {
                guard let liveProtected = box.liveProtectedLowerIdsIfReadyForFullPurge(forAreaPath: areaPath) else {
                    return
                }
                let keepLower = knownLower.union(liveProtected)
                for storedID in oauth.store.storedServerIDs() where !keepLower.contains(storedID.lowercased()) {
                    oauth.removeAll(for: storedID)
                }
            }
            return
        }
        let known = Set(sdb.modelContextServerList().map(\.id))
        Task.detached(priority: .utility) { oauth.purge(keeping: known) }
    }

    func updateFromDatabase() {
        if usesDataAreaForMCP {
            servers.send(allServersInDataArea())
            return
        }
        servers.send(sdb.modelContextServerList())
    }

    func server(with identifier: ModelContextServer.ID?) -> ModelContextServer? {
        guard let identifier else { return nil }
        if usesDataAreaForMCP { return serverInDataArea(with: identifier) }
        return sdb.modelContextServerWith(identifier)
    }

    func create(block: Storage.ModelContextServerMakeInitDataBlock? = nil) -> ModelContextServer {
        if usesDataAreaForMCP {
            let server = ModelContextServer()
            block?(server)
            server.repairEmptyObjectIdIfNeeded()
            let now = Date.now
            server.update(\.creation, to: now)
            server.markModified(now)
            guard dataAreaForMCP?.access.isReadOnly != true else { return server }
            if dataAreaForMCP == nil, FDConvSession.rootState() != .opening {
                Logger.network.errorFile("[SmallFiles] refusing MCP server create: data area is unavailable")
                return server
            }
            setEnabled(server.isEnabled, for: server.id)
            saveServerInDataArea(server)
            return server
        }
        let server = sdb.modelContextServerMake(block)
        setEnabled(server.isEnabled, for: server.id)
        updateFromDatabase()
        return server
    }

    func remove(_ identifier: ModelContextServer.ID) {
        if usesDataAreaForMCP {
            removeServerInDataArea(identifier)
            return
        }
        defer { updateFromDatabase() }
        sdb.modelContextServerRemove(identifier: identifier)
        enabledStore.remove(serverID: identifier)
        syncEnabledStateFromStore()
        oauth.removeAll(for: identifier)
    }

    func edit(
        identifier: ModelContextServer.ID,
        skipSync: Bool = false,
        updatesSecrets: Bool = false,
        block: @escaping (inout ModelContextServer) -> Void,
    ) {
        if usesDataAreaForMCP {
            editServerInDataArea(identifier: identifier, skipSync: skipSync, updatesSecrets: updatesSecrets, block: block)
            return
        }
        defer { updateFromDatabase() }
        let previous = sdb.modelContextServerWith(identifier)
        sdb.modelContextServerEdit(identifier: identifier, skipSync: skipSync, block)
        let current = sdb.modelContextServerWith(identifier)
        if let before = previous?.endpoint, let after = current?.endpoint, before != after { oauth.removeAll(for: identifier) }
        if previous.map(Self.configFingerprint) != current.map(Self.configFingerprint) {
            Task { @MainActor in self.disconnectAndReset(identifier) }
        }
    }
}
