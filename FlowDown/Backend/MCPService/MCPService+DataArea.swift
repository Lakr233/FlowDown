import Combine
import Foundation
import os
import Storage

/// Thread-safe data-area overlay and strictly-in-memory runtime status for `MCPService` (step 3, commit 5).
final class MCPDataAreaBox: @unchecked Sendable {
    struct RuntimeStatus: Equatable, Sendable {
        var connectionStatus: ModelContextServer.ConnectionStatus = .disconnected
        var lastConnected: Date?
        var capabilities: StringArrayCodable?
    }

    struct PurgeReadiness: Sendable {
        let canFullPurge: Bool
        /// Lowercased objectIds explicitly confirmed on disk in `Deleted/*.fdmcp` (excludes unconfirmed local deletes).
        let deletedLowerIds: Set<String>
    }

    private struct State {
        var areaRootPath: String?
        /// Whether at least one `SmallFileStore.loadAll` has been adopted for `areaRootPath`.
        var hasCompletedInitialLoad = false
        /// Filenames of `.fdmcp` files currently downloading from iCloud.
        var downloadingFiles: [String] = []
        /// Lowercased objectId -> stripped `.fdmcp` config (no header, no runtime status).
        var files: [String: MCPServerFile] = [:]
        /// Lowercased objectIds present in `Deleted/*.fdmcp`.
        var remoteDeletedIds: Set<String> = []
        /// Lowercased objectIds deleted locally while disk delete is in flight.
        var localDeletedIds: Set<String> = []
        /// Corrupt `.fdmcp` filenames with no valid conflict version.
        var unreadableFiles: [String] = []
        /// Per-device in-memory runtime status (never persisted to `.fdmcp`).
        var runtimeStatus: [String: RuntimeStatus] = [:]
        /// Lowercased objectId -> monotonic generation while a local write is in flight.
        var pendingWriteGeneration: [String: Int] = [:]
        var nextWriteGeneration = 0
        var secretStore: SecretStore = .shared
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let syncLog = SmallFileSyncLog()

    var secretStore: SecretStore {
        get { state.withLock { $0.secretStore } }
        set { state.withLock { $0.secretStore = newValue } }
    }

    var unreadableFiles: [String] {
        state.withLock { $0.unreadableFiles }
    }

    var hasCompletedInitialLoad: Bool {
        state.withLock { $0.hasCompletedInitialLoad }
    }

    var downloadingFiles: [String] {
        state.withLock { $0.downloadingFiles }
    }

    func reset() {
        state.withLock { s in
            s.areaRootPath = nil
            s.hasCompletedInitialLoad = false
            s.downloadingFiles = []
            s.files = [:]
            s.remoteDeletedIds = []
            s.localDeletedIds = []
            s.unreadableFiles = []
            s.runtimeStatus = [:]
            s.pendingWriteGeneration = [:]
        }
    }

    func syncAreaIfNeeded(_ area: (any DataArea)?) {
        let targetPath = area?.rootURL.standardizedFileURL.path
        state.withLock { s in
            guard s.areaRootPath != targetPath else { return }
            s.areaRootPath = targetPath
            s.hasCompletedInitialLoad = false
            s.downloadingFiles = []
            s.files = [:]
            s.remoteDeletedIds = []
            s.localDeletedIds = []
            s.unreadableFiles = []
            s.runtimeStatus = [:]
            s.pendingWriteGeneration = [:]
        }
    }

    /// Whether adopting `result` would change nothing.
    func holds(_ result: SmallFileLoadResult<MCPServerFile>, areaRootPath: String) -> Bool {
        let files = Dictionary(
            result.items.filter { !result.deletedIds.contains($0.objectId.lowercased()) }.map { ($0.objectId.lowercased(), $0) },
            uniquingKeysWith: { $1 },
        )
        return state.withLock { s in
            guard s.areaRootPath == areaRootPath, s.hasCompletedInitialLoad, s.pendingWriteGeneration.isEmpty, s.localDeletedIds.isEmpty else { return false }
            return s.files == files && s.remoteDeletedIds == result.deletedIds && s.unreadableFiles == result.unreadableFiles
                && s.downloadingFiles == result.downloadingFiles
        }
    }

    func adoptLoad(_ result: SmallFileLoadResult<MCPServerFile>, areaRootPath: String) {
        syncLog.note(result, areaRootPath: areaRootPath)
        state.withLock { s in
            if s.areaRootPath != areaRootPath {
                s.areaRootPath = areaRootPath
                s.files = [:]
                s.remoteDeletedIds = []
                s.localDeletedIds = []
                s.runtimeStatus = [:]
                s.pendingWriteGeneration = [:]
            }
            s.hasCompletedInitialLoad = true
            s.downloadingFiles = result.downloadingFiles
            s.remoteDeletedIds = result.deletedIds
            s.unreadableFiles = result.unreadableFiles
            for id in Array(s.localDeletedIds) where result.deletedIds.contains(id) {
                s.localDeletedIds.remove(id)
            }
            var next: [String: MCPServerFile] = [:]
            for item in result.items {
                let key = item.objectId.lowercased()
                guard !s.remoteDeletedIds.contains(key), !s.localDeletedIds.contains(key) else { continue }
                if s.pendingWriteGeneration[key] != nil, let optimistic = s.files[key] {
                    next[key] = optimistic
                } else {
                    next[key] = item
                }
            }
            for (key, _) in s.pendingWriteGeneration where next[key] == nil && !s.remoteDeletedIds.contains(key) && !s.localDeletedIds.contains(key) {
                if let optimistic = s.files[key] { next[key] = optimistic }
            }
            s.files = next
        }
    }

    func purgeReadiness(forAreaPath areaRootPath: String?) -> PurgeReadiness {
        state.withLock { s in
            guard let areaRootPath, s.areaRootPath == areaRootPath else {
                return PurgeReadiness(canFullPurge: false, deletedLowerIds: [])
            }
            let ready = s.hasCompletedInitialLoad && s.downloadingFiles.isEmpty
            return PurgeReadiness(
                canFullPurge: ready,
                deletedLowerIds: s.remoteDeletedIds,
            )
        }
    }

    func snapshot(forAreaPath areaRootPath: String?) -> (
        files: [String: MCPServerFile],
        deletedIds: Set<String>,
        runtimeStatus: [String: RuntimeStatus],
    ) {
        state.withLock { s in
            if let areaRootPath, s.areaRootPath != areaRootPath {
                return ([:], [], [:])
            }
            return (s.files, s.remoteDeletedIds.union(s.localDeletedIds), s.runtimeStatus)
        }
    }

    func file(for id: String, areaRootPath: String?) -> (file: MCPServerFile?, isDeleted: Bool, runtime: RuntimeStatus?) {
        let key = id.lowercased()
        return state.withLock { s in
            if let areaRootPath, s.areaRootPath != areaRootPath {
                return (nil, false, nil)
            }
            if s.remoteDeletedIds.contains(key) || s.localDeletedIds.contains(key) {
                return (nil, true, nil)
            }
            return (s.files[key], false, s.runtimeStatus[key])
        }
    }

    func updateRuntimeStatus(for id: String, mutate: (inout RuntimeStatus) -> Void) {
        let key = id.lowercased()
        state.withLock { s in
            var current = s.runtimeStatus[key] ?? RuntimeStatus()
            mutate(&current)
            s.runtimeStatus[key] = current
        }
    }

    func recordOptimisticWrite(_ file: MCPServerFile, areaRootPath: String?) -> Int {
        let key = file.objectId.lowercased()
        return state.withLock { s in
            if let areaRootPath, s.areaRootPath != areaRootPath {
                s.areaRootPath = areaRootPath
                s.hasCompletedInitialLoad = false
                s.downloadingFiles = []
                s.files = [:]
                s.remoteDeletedIds = []
                s.localDeletedIds = []
                s.unreadableFiles = []
                s.runtimeStatus = [:]
                s.pendingWriteGeneration = [:]
            }
            s.remoteDeletedIds.remove(key)
            s.localDeletedIds.remove(key)
            s.files[key] = file
            s.nextWriteGeneration += 1
            let token = s.nextWriteGeneration
            s.pendingWriteGeneration[key] = token
            return token
        }
    }

    /// For a write that is done, as `CloudModelDataAreaBox` does it: a load from before the write may still be on its way.
    func clearPendingWriteAfterEarlierLoads(id: String, generation: Int) {
        DispatchQueue.main.async { self.clearPendingWrite(id: id, generation: generation) }
    }

    func clearPendingWrite(id: String, generation: Int) {
        let key = id.lowercased()
        state.withLock { s in
            if s.pendingWriteGeneration[key] == generation {
                s.pendingWriteGeneration.removeValue(forKey: key)
            }
        }
    }

    func recordOptimisticDelete(id: String, areaRootPath: String?) {
        let key = id.lowercased()
        state.withLock { s in
            if let areaRootPath, s.areaRootPath != areaRootPath {
                s.areaRootPath = areaRootPath
                s.hasCompletedInitialLoad = false
                s.downloadingFiles = []
                s.files = [:]
                s.remoteDeletedIds = []
                s.localDeletedIds = []
                s.unreadableFiles = []
                s.runtimeStatus = [:]
                s.pendingWriteGeneration = [:]
            }
            s.files.removeValue(forKey: key)
            s.runtimeStatus.removeValue(forKey: key)
            s.pendingWriteGeneration.removeValue(forKey: key)
            s.localDeletedIds.insert(key)
        }
    }

    func clearOptimisticDelete(id: String) {
        let key = id.lowercased()
        state.withLock { s in
            _ = s.localDeletedIds.remove(key)
        }
    }

    func existingModifiedMs(for id: String) -> Int64? {
        let key = id.lowercased()
        return state.withLock { $0.files[key]?.effectiveModifiedMs }
    }
}

extension MCPService {
    /// Active data area for MCP servers.
    var dataAreaForMCP: (any DataArea)? {
        if let active = SmallFilesCoordinator.shared.activeArea {
            return active
        }
        guard let root = FDConvSession.packageRootWithoutWaiting() else { return nil }
        return DataAreaRegistry.area(containing: root)
    }

    /// Keychain secrets store used by `MCPService` (injectable for fake-Keychain testing).
    var secretStore: SecretStore {
        get { mcpDataArea.secretStore }
        set { mcpDataArea.secretStore = newValue }
    }

    /// Count of corrupt `.fdmcp` files with no valid conflict version.
    var unreadableMCPServerCount: Int { mcpDataArea.unreadableFiles.count }

    /// Filenames of corrupt `.fdmcp` files with no valid conflict version.
    var unreadableMCPServerFiles: [String] { mcpDataArea.unreadableFiles }

    func resetDataAreaState() {
        mcpDataArea.reset()
        updateFromDatabase()
        secretStateChangedPublisher.send(())
    }

    func adoptDataAreaLoad(_ result: SmallFileLoadResult<MCPServerFile>, for area: any DataArea) {
        mcpDataArea.adoptLoad(result, areaRootPath: area.rootURL.standardizedFileURL.path)
        updateFromDatabase()
        purgeOrphanedAuthorization()
        purgeOrphanedEnabledStates()
        secretStateChangedPublisher.send(())
        LaunchLoadCoordinator.shared.finish(.tools)
    }

    /// Whether the servers published are what `result` and the Keychain say now: each header is read once, off the main
    /// thread.
    func shows(_ result: SmallFileLoadResult<MCPServerFile>, for area: any DataArea) -> Bool {
        guard mcpDataArea.holds(result, areaRootPath: area.rootURL.standardizedFileURL.path) else { return false }
        let store = secretStore
        let shown = Dictionary(servers.value.map { ($0.objectId.lowercased(), $0) }, uniquingKeysWith: { $1 })
        return result.items.allSatisfy { item in
            let key = item.objectId.lowercased()
            return result.deletedIds.contains(key) || shown[key]?.header == store.readMCPHeader(for: item) ?? ""
        }
    }

    /// Re-reads Keychain live on app foreground so newly synced headers clear missing-secret notices immediately.
    func refreshSecretsOnForeground() {
        updateFromDatabase()
        secretStateChangedPublisher.send(())
    }

    /// Live Keychain status check for `serverID`. NEVER caches a missing secret.
    func mcpSecretStatus(for serverID: ModelContextServer.ID) -> SmallFileSecretStatus {
        let area = dataAreaForMCP
        mcpDataArea.syncAreaIfNeeded(area)
        let lookup = mcpDataArea.file(for: serverID, areaRootPath: area?.rootURL.standardizedFileURL.path)
        guard !lookup.isDeleted, let file = lookup.file else {
            return .available
        }

        if let header = secretStore.readMCPHeader(for: file), !header.isEmpty {
            if let area {
                let failureFile = LocalSecretFailures.fileURL(for: area)
                if LocalSecretFailures.hasFailure(kind: .mcp, id: file.objectId, in: failureFile) {
                    DataAreaQueue.smallFiles(.mcp).enqueue {
                        try? LocalSecretFailures.clearFailure(kind: .mcp, id: file.objectId, in: failureFile)
                    }
                }
            }
            return .available
        }

        if let area, LocalSecretFailures.hasFailure(kind: .mcp, id: file.objectId, in: LocalSecretFailures.fileURL(for: area)) {
            return .saveFailed
        }
        if file.hasSecret == true {
            return .missingOnDevice
        }
        return .available
    }

    func isMissingSecret(forServer serverID: ModelContextServer.ID) -> Bool {
        mcpSecretStatus(for: serverID) != .available
    }

    func missingSecretMessage(forServer serverID: ModelContextServer.ID) -> String? {
        switch mcpSecretStatus(for: serverID) {
        case .available:
            nil
        case .missingOnDevice:
            String(localized: "Headers are not on this device yet.")
        case .saveFailed:
            String(localized: "Please re-enter the headers.")
        }
    }

    /// Returns a server hydrated with its live Keychain header for explicit user export.
    func hydratedServerForExport(_ server: ModelContextServer) -> ModelContextServer {
        if let live = self.server(with: server.id) {
            if !live.header.isEmpty || server.header.isEmpty { return live }
        }
        return server
    }

    // MARK: Data-Area CRUD

    func allServersInDataArea() -> [ModelContextServer] {
        let area = dataAreaForMCP
        mcpDataArea.syncAreaIfNeeded(area)
        let snapshot = mcpDataArea.snapshot(forAreaPath: area?.rootURL.standardizedFileURL.path)
        let store = secretStore

        var mergedByLowerId: [String: ModelContextServer] = [:]
        // Pre-6.0 DB overlay (retired once Phase 1 small-file migration completes for `area`; Ato 5817 item 2).
        if DataAreaMigrationCoordinator.shared.shouldOverlayLegacySmallFiles(for: area) {
            for row in legacyDB.modelContextServerList() {
                let key = row.objectId.lowercased()
                guard !key.isEmpty, !snapshot.deletedIds.contains(key) else { continue }
                if let rt = snapshot.runtimeStatus[key] {
                    mergedByLowerId[key] = row.clone(
                        lastConnected: .some(rt.lastConnected ?? row.lastConnected),
                        connectionStatus: rt.connectionStatus,
                        capabilities: rt.capabilities ?? row.capabilities,
                    )
                } else {
                    mergedByLowerId[key] = row.clone(connectionStatus: .disconnected)
                }
            }
        }
        // Data-area `.fdmcp` files override DB rows, hydrate header live from Keychain, and overlay runtime status.
        for (key, file) in snapshot.files where !snapshot.deletedIds.contains(key) {
            let liveHeader = store.readMCPHeader(for: file) ?? ""
            let rt = snapshot.runtimeStatus[key]
            mergedByLowerId[key] = file.makeServer(
                header: liveHeader,
                lastConnected: rt?.lastConnected,
                connectionStatus: rt?.connectionStatus ?? .disconnected,
                capabilities: rt?.capabilities,
            )
        }
        return mergedByLowerId.values.sorted {
            if $0.creation != $1.creation { return $0.creation < $1.creation }
            return $0.objectId < $1.objectId
        }
    }

    func serverInDataArea(with identifier: ModelContextServer.ID) -> ModelContextServer? {
        let area = dataAreaForMCP
        mcpDataArea.syncAreaIfNeeded(area)
        let lookup = mcpDataArea.file(for: identifier, areaRootPath: area?.rootURL.standardizedFileURL.path)
        guard !lookup.isDeleted else { return nil }
        if let file = lookup.file {
            let liveHeader = secretStore.readMCPHeader(for: file) ?? ""
            if !liveHeader.isEmpty, let area {
                let failureFile = LocalSecretFailures.fileURL(for: area)
                if LocalSecretFailures.hasFailure(kind: .mcp, id: file.objectId, in: failureFile) {
                    DataAreaQueue.smallFiles(.mcp).enqueue {
                        try? LocalSecretFailures.clearFailure(kind: .mcp, id: file.objectId, in: failureFile)
                    }
                }
            }
            return file.makeServer(
                header: liveHeader,
                lastConnected: lookup.runtime?.lastConnected,
                connectionStatus: lookup.runtime?.connectionStatus ?? .disconnected,
                capabilities: lookup.runtime?.capabilities,
            )
        }
        guard DataAreaMigrationCoordinator.shared.shouldOverlayLegacySmallFiles(for: area),
              let row = legacyDB.modelContextServerWith(identifier)
        else { return nil }
        if let rt = lookup.runtime {
            return row.clone(
                lastConnected: .some(rt.lastConnected ?? row.lastConnected),
                connectionStatus: rt.connectionStatus,
                capabilities: rt.capabilities ?? row.capabilities,
            )
        }
        return row
    }

    func saveServerInDataArea(
        _ server: ModelContextServer,
        secretPolicy: SmallFileSecretSavePolicy = .updateFromModel,
        replacing replaced: MCPServerFile? = nil,
    ) {
        server.repairEmptyObjectIdIfNeeded()
        let area = dataAreaForMCP
        guard area?.access.isReadOnly != true else { return }
        if area == nil, FDConvSession.rootState() != .opening {
            Logger.network.errorFile("[SmallFiles] refusing MCP server write for \(server.objectId): data area is unavailable")
            return
        }
        mcpDataArea.syncAreaIfNeeded(area)

        let now = Date.now
        let nowMs = ConversationTimestamp.milliseconds(of: now)
        let previousMs = mcpDataArea.existingModifiedMs(for: server.objectId)
        let modifiedMs = previousMs.map { max(ConversationTimestamp.after($0), nowMs) } ?? nowMs
        server.markModified(now)
        server.update(\.removed, to: false)

        let expectsSecret: Bool
        let headerToStore: String?
        let shouldUpdateKeychain: Bool
        switch secretPolicy {
        case .updateFromModel:
            expectsSecret = ModelContextServer.expectsSecret(header: server.header)
            headerToStore = server.header.isEmpty ? nil : server.header
            shouldUpdateKeychain = true
        case let .preserveExisting(preservedHasSecret):
            expectsSecret = preservedHasSecret
            headerToStore = nil
            shouldUpdateKeychain = false
            if let replaced { secretStore.goOnWithOwnMCPHeader(from: replaced, to: modifiedMs, endpoint: server.endpoint) }
        }

        let store = secretStore
        // When the data area is already resolved (and confirmed writable above), persist Keychain synchronously so
        // immediate reads see the updated header; while still `.opening`, wait until targetArea is verified writable.
        if shouldUpdateKeychain, let area {
            var keychainWriteFailed = false
            do {
                try store.writeMCPHeader(headerToStore, for: server.objectId)
            } catch {
                keychainWriteFailed = expectsSecret
                Logger.network.errorFile("[SmallFiles] failed to write Keychain header for MCP server \(server.objectId): \(error.logCode)")
            }

            let failureFile = LocalSecretFailures.fileURL(for: area)
            if keychainWriteFailed {
                try? LocalSecretFailures.recordFailure(kind: .mcp, id: server.objectId, in: failureFile, now: now)
            } else {
                try? LocalSecretFailures.clearFailure(kind: .mcp, id: server.objectId, in: failureFile)
            }
        }

        let file = MCPServerFile(server: server, modifiedMs: modifiedMs, hasSecret: expectsSecret, stripSecrets: true)
        let writeGen = mcpDataArea.recordOptimisticWrite(file, areaRootPath: area?.rootURL.standardizedFileURL.path)
        updateFromDatabase()
        secretStateChangedPublisher.send(())

        let capturedArea = area
        let serverId = file.objectId
        let box = mcpDataArea
        final class WeakMCPService: @unchecked Sendable {
            weak var value: MCPService?
            init(_ value: MCPService) { self.value = value }
        }
        let weakService = WeakMCPService(self)
        DataAreaQueue.smallFiles(.mcp).enqueue {
            defer { box.clearPendingWriteAfterEarlierLoads(id: serverId, generation: writeGen) }
            let targetArea: (any DataArea)? = capturedArea ?? (try? FDConvSession.packageRoot()).flatMap {
                DataAreaRegistry.area(containing: $0)
            }
            guard let targetArea, DataAreaRegistry.area(containing: targetArea.rootURL) === targetArea else {
                box.clearPendingWrite(id: serverId, generation: writeGen)
                DispatchQueue.main.async {
                    guard let service = weakService.value else { return }
                    service.updateFromDatabase()
                    service.secretStateChangedPublisher.send(())
                }
                return
            }
            if targetArea.access.isReadOnly {
                Logger.network.errorFile("[SmallFiles] refusing save of \(serverId).fdmcp into read-only data area")
                box.clearPendingWrite(id: serverId, generation: writeGen)
                let refreshed = SmallFileStore.loadAll(MCPServerFile.self, in: targetArea)
                DispatchQueue.main.async {
                    weakService.value?.adoptDataAreaLoad(refreshed, for: targetArea)
                }
                return
            }
            if capturedArea == nil, shouldUpdateKeychain {
                var keychainWriteFailed = false
                do {
                    try store.writeMCPHeader(headerToStore, for: serverId)
                } catch {
                    keychainWriteFailed = expectsSecret
                    Logger.network.errorFile("[SmallFiles] failed to write Keychain header for MCP server \(serverId): \(error.logCode)")
                }
                let failureFile = LocalSecretFailures.fileURL(for: targetArea)
                if keychainWriteFailed {
                    try? LocalSecretFailures.recordFailure(kind: .mcp, id: serverId, in: failureFile, now: now)
                } else {
                    try? LocalSecretFailures.clearFailure(kind: .mcp, id: serverId, in: failureFile)
                }
            }
            do {
                try SmallFileStore.save(file, in: targetArea)
                if capturedArea == nil, shouldUpdateKeychain {
                    DispatchQueue.main.async {
                        guard let service = weakService.value else { return }
                        service.updateFromDatabase()
                        service.secretStateChangedPublisher.send(())
                    }
                }
            } catch {
                Logger.network.errorFile("[SmallFiles] cannot save \(serverId).fdmcp: \(error.logCode)")
                box.clearPendingWrite(id: serverId, generation: writeGen)
                let refreshed = SmallFileStore.loadAll(MCPServerFile.self, in: targetArea)
                DispatchQueue.main.async {
                    weakService.value?.adoptDataAreaLoad(refreshed, for: targetArea)
                }
            }
        }
    }

    func editServerInDataArea(
        identifier: ModelContextServer.ID,
        skipSync: Bool,
        updatesSecrets: Bool = false,
        block: @escaping (inout ModelContextServer) -> Void,
    ) {
        if skipSync {
            // Runtime-only state (`connectionStatus`, `lastConnected`, discovered `capabilities`): strictly in memory,
            // NEVER touches `.fdmcp` on disk or Keychain or legacy database.
            guard let existing = serverInDataArea(with: identifier) else { return }
            var copy = existing.clone()
            block(&copy)
            mcpDataArea.updateRuntimeStatus(for: identifier) { rt in
                rt.connectionStatus = copy.connectionStatus
                rt.lastConnected = copy.lastConnected
                rt.capabilities = copy.capabilities
            }
            updateFromDatabase()
            return
        }

        let area = dataAreaForMCP
        guard area?.access.isReadOnly != true else { return }
        if area == nil, FDConvSession.rootState() != .opening {
            Logger.network.errorFile("[SmallFiles] refusing MCP server edit for \(identifier): data area is unavailable")
            return
        }
        mcpDataArea.syncAreaIfNeeded(area)
        let lookup = mcpDataArea.file(for: identifier, areaRootPath: area?.rootURL.standardizedFileURL.path)
        guard !lookup.isDeleted else { return }

        let previous: ModelContextServer
        let liveHeader: String?
        let replaced: MCPServerFile
        if let file = lookup.file {
            replaced = file
            liveHeader = secretStore.readMCPHeader(for: file)
            if let liveHeader, !liveHeader.isEmpty, let area {
                let failureFile = LocalSecretFailures.fileURL(for: area)
                if LocalSecretFailures.hasFailure(kind: .mcp, id: file.objectId, in: failureFile) {
                    DataAreaQueue.smallFiles(.mcp).enqueue {
                        try? LocalSecretFailures.clearFailure(kind: .mcp, id: file.objectId, in: failureFile)
                    }
                }
            }
            previous = file.makeServer(
                header: liveHeader ?? "",
                lastConnected: lookup.runtime?.lastConnected,
                connectionStatus: lookup.runtime?.connectionStatus ?? .disconnected,
                capabilities: lookup.runtime?.capabilities,
            )
        } else {
            guard DataAreaMigrationCoordinator.shared.shouldOverlayLegacySmallFiles(for: area),
                  let row = legacyDB.modelContextServerWith(identifier)
            else { return }
            liveHeader = nil
            replaced = MCPServerFile(server: row, stripSecrets: false)
            // Another device's header may be stored already.
            _ = try? secretStore.keepMCPHeaderBesideAnother(of: replaced)
            if let rt = lookup.runtime {
                previous = row.clone(
                    lastConnected: .some(rt.lastConnected ?? row.lastConnected),
                    connectionStatus: rt.connectionStatus,
                    capabilities: rt.capabilities ?? row.capabilities,
                )
            } else {
                previous = row
            }
        }

        var current = previous.clone()
        block(&current)

        let sameObjectId = current.objectId.lowercased() == previous.objectId.lowercased()
        let secretFieldChanged = current.header != previous.header
        let secretPolicy: SmallFileSecretSavePolicy
        if sameObjectId, !secretFieldChanged || current.header.isEmpty, secretStore.ownMCPSecret(inUseFor: replaced) != nil {
            // What only this device keeps stays here until another header is entered. Taking it away leaves the one for all devices
            // alone, which was never seen here.
            if secretFieldChanged {
                do { try secretStore.deleteLocalFallbackMCPHeader(for: previous.objectId) } catch {
                    Logger.network.errorFile("[SmallFiles] cannot delete the header of MCP server \(previous.objectId): \(error.logCode)")
                }
            }
            secretPolicy = .preserveExisting(hasSecret: true)
        } else if sameObjectId, !updatesSecrets, !secretFieldChanged, let existingFile = lookup.file {
            let hasLocalFailure: Bool = if let area {
                LocalSecretFailures.hasFailure(kind: .mcp, id: previous.objectId, in: LocalSecretFailures.fileURL(for: area))
            } else {
                false
            }
            let liveKeychainMissing = liveHeader == nil || liveHeader?.isEmpty == true
            if liveKeychainMissing {
                secretPolicy = .preserveExisting(hasSecret: existingFile.hasSecret == true || hasLocalFailure)
            } else {
                secretPolicy = .preserveExisting(hasSecret: ModelContextServer.expectsSecret(header: current.header))
            }
        } else {
            secretPolicy = .updateFromModel
        }

        saveServerInDataArea(current, secretPolicy: secretPolicy, replacing: replaced)

        if previous.endpoint != current.endpoint {
            oauth.removeAll(for: identifier)
        }
        if Self.configFingerprint(previous) != Self.configFingerprint(current) {
            Task { @MainActor in self.disconnectAndReset(identifier) }
        }
    }

    func removeServerInDataArea(_ identifier: ModelContextServer.ID) {
        let area = dataAreaForMCP
        guard area?.access.isReadOnly != true else { return }
        if area == nil, FDConvSession.rootState() != .opening {
            Logger.network.errorFile("[SmallFiles] refusing MCP server delete for \(identifier): data area is unavailable")
            return
        }
        mcpDataArea.syncAreaIfNeeded(area)
        mcpDataArea.recordOptimisticDelete(id: identifier, areaRootPath: area?.rootURL.standardizedFileURL.path)
        updateFromDatabase()
        secretStateChangedPublisher.send(())

        let capturedArea = area
        let store = secretStore
        let capturedEnabledStore = enabledStore
        let capturedOAuth = oauth
        let box = mcpDataArea
        final class WeakMCPService: @unchecked Sendable {
            weak var value: MCPService?
            init(_ value: MCPService) { self.value = value }
        }
        let weakService = WeakMCPService(self)
        DataAreaQueue.smallFiles(.mcp).enqueue {
            let targetArea: (any DataArea)? = capturedArea ?? (try? FDConvSession.packageRoot()).flatMap {
                DataAreaRegistry.area(containing: $0)
            }
            guard let targetArea, DataAreaRegistry.area(containing: targetArea.rootURL) === targetArea else {
                box.clearOptimisticDelete(id: identifier)
                DispatchQueue.main.async {
                    guard let service = weakService.value else { return }
                    service.updateFromDatabase()
                    service.secretStateChangedPublisher.send(())
                }
                return
            }
            if targetArea.access.isReadOnly {
                Logger.network.errorFile("[SmallFiles] refusing delete of \(identifier).fdmcp in read-only data area")
                box.clearOptimisticDelete(id: identifier)
                let refreshed = SmallFileStore.loadAll(MCPServerFile.self, in: targetArea)
                DispatchQueue.main.async {
                    weakService.value?.adoptDataAreaLoad(refreshed, for: targetArea)
                }
                return
            }
            do {
                try SmallFileStore.delete(id: identifier, kind: .mcp, in: targetArea, secretStore: store)
                capturedEnabledStore.remove(serverID: identifier)
                capturedOAuth.removeAll(for: identifier)
                DispatchQueue.main.async {
                    weakService.value?.syncEnabledStateFromStore()
                }
            } catch {
                Logger.network.errorFile("[SmallFiles] cannot delete \(identifier).fdmcp: \(error.logCode)")
                box.clearOptimisticDelete(id: identifier)
                let refreshed = SmallFileStore.loadAll(MCPServerFile.self, in: targetArea)
                DispatchQueue.main.async {
                    weakService.value?.adoptDataAreaLoad(refreshed, for: targetArea)
                }
            }
        }
    }

    /// Awaits all pending off-main `.fdmcp` writes/deletes (for tests).
    func waitForPendingMCPWrites() async {
        _ = try? await DataAreaQueue.smallFiles(.mcp).perform {}
    }
}
