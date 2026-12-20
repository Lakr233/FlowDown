import CloudKit
import Digger
import Foundation
import Logger
import os
import Storage
import UIKit
import ZIPFoundation

enum DataMaintenance {
    /// Injectable targets used by unit tests to exercise `reset()` end-to-end inside an isolated sandbox without
    /// wiping the host test runner or calling `exit(0)`.
    struct ResetTargets: @unchecked Sendable {
        let documents: [URL]
        let library: [URL]
        let temporary: URL
        let databaseDir: URL
        let defaults: UserDefaults
        let domain: String
        let cleanCaches: @Sendable () -> Void
        let sdbReset: @Sendable () -> Void

        init(
            documents: [URL],
            library: [URL],
            temporary: URL,
            databaseDir: URL,
            defaults: UserDefaults,
            domain: String,
            cleanCaches: @escaping @Sendable () -> Void = { DataMaintenance.cleanCaches() },
            sdbReset: @escaping @Sendable () -> Void,
        ) {
            self.documents = documents
            self.library = library
            self.temporary = temporary
            self.databaseDir = databaseDir
            self.defaults = defaults
            self.domain = domain
            self.cleanCaches = cleanCaches
            self.sdbReset = sdbReset
        }
    }

    private struct Hooks {
        var secretStore: SecretStore = .shared
        var appGroupCloudModelsURL: @Sendable () -> URL? = { AppGroup.sharedCloudModelsURL }
        var localModelDirProvider: @Sendable () -> URL = { ModelManager.shared.localModelDir }
        var evaluationDeleteHandler: @Sendable () throws -> Void = { try EvaluationSessionManager.shared.deleteAll() }
        var iCloudAreaRootProvider: (@Sendable () -> URL?)?
        var legacyCloudKitDeleteHandler: (@Sendable (Duration) async throws -> Void)?
        var resetTargetsProvider: (@Sendable () -> ResetTargets)?
        var terminationHandler: (@MainActor () -> Void)?
    }

    private static let hooks = OSAllocatedUnfairLock(initialState: Hooks())

    static var secretStore: SecretStore {
        get { hooks.withLock { $0.secretStore } }
        set { hooks.withLock { $0.secretStore = newValue } }
    }

    static var appGroupCloudModelsURL: @Sendable () -> URL? {
        get { hooks.withLock { $0.appGroupCloudModelsURL } }
        set { hooks.withLock { $0.appGroupCloudModelsURL = newValue } }
    }

    static var localModelDirProvider: @Sendable () -> URL {
        get { hooks.withLock { $0.localModelDirProvider } }
        set { hooks.withLock { $0.localModelDirProvider = newValue } }
    }

    static var evaluationDeleteHandler: @Sendable () throws -> Void {
        get { hooks.withLock { $0.evaluationDeleteHandler } }
        set { hooks.withLock { $0.evaluationDeleteHandler = newValue } }
    }

    static var iCloudAreaRootProvider: (@Sendable () -> URL?)? {
        get { hooks.withLock { $0.iCloudAreaRootProvider } }
        set { hooks.withLock { $0.iCloudAreaRootProvider = newValue } }
    }

    static var legacyCloudKitDeleteHandler: (@Sendable (Duration) async throws -> Void)? {
        get { hooks.withLock { $0.legacyCloudKitDeleteHandler } }
        set { hooks.withLock { $0.legacyCloudKitDeleteHandler = newValue } }
    }

    static var resetTargetsProvider: (@Sendable () -> ResetTargets)? {
        get { hooks.withLock { $0.resetTargetsProvider } }
        set { hooks.withLock { $0.resetTargetsProvider = newValue } }
    }

    static var terminationHandler: (@MainActor () -> Void)? {
        get { hooks.withLock { $0.terminationHandler } }
        set { hooks.withLock { $0.terminationHandler = newValue } }
    }

    static func resetHooksForTesting() {
        hooks.withLock { $0 = Hooks() }
    }

    @MainActor
    static func cleanUp() {
        cleanCaches()
        removeContents(of: FileManager.default.temporaryDirectory, keeping: [SyncEngine.temporaryDirectory])
        ConversationManager.shared.removeAllEditorObjects()
    }

    static func cleanCaches() {
        DiggerCache.cleanDownloadFiles()
        DiggerCache.cleanDownloadTempFiles()
        LogStore.shared.clear()
        LogStore.shared.clearLegacyCacheDirectory()
    }

    static func removeContents(of directory: URL, keeping kept: [URL] = []) {
        let fm = FileManager.default
        let keptPaths = Set(kept.map(\.standardizedFileURL.path))
        for item in (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isSymbolicLinkKey])) ?? []
            where !keptPaths.contains(item.standardizedFileURL.path)
        {
            if (try? item.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true { continue }
            try? fm.removeItem(at: item)
        }
    }

    static func eraseAllData() async throws {
        guard ConversationSessionManager.usesConversationFile() else {
            let erased = await ConversationManager.shared.endAllRepliesBeforeErase()
            do { try sdb.eraseAllData() } catch {
                await reloadAfterErase(erasedConversations: erased)
                throw error
            }
            removeContents(of: localModelDirProvider())
            try? evaluationDeleteHandler()
            await reloadAfterErase(erasedConversations: erased)
            return
        }

        try await DataAreaSwitchCoordinator.shared.runSerializedOperation {
            await DataAreaMigrationCoordinator.shared.stopAndWait()
            let erased = await ConversationManager.shared.endAllRepliesBeforeErase()
            let sdbConversationIds = sdb.conversationList().map(\.id)
            let sdbCloudModelIds = sdb.cloudModelList().map(\.objectId)
            let sdbMCPServerIds = sdb.modelContextServerList().map(\.objectId)
            let sdbTemplateIds = sdb.templateList().map(\.objectId)
            var activeArea = resolveActiveDataArea()
            if activeArea == nil {
                activeArea = try await DataAreaQueue.shared.perform {
                    try FDConvDataArea.prepare().area
                }
            }

            await MainActor.run {
                ChatSelection.shared.select(.none)
                ConversationSessionManager.shared.closeAndInvalidateAllSessions()
            }
            await ConversationManager.shared.files.resetAndStopReconciler()
            await SmallFilesCoordinator.shared.deactivate()
            await DataAreaQueue.drainAllQueues()

            if let activeArea, case let .readOnly(version) = activeArea.access {
                await ConversationManager.switchDataArea(to: activeArea)
                await SmallFilesCoordinator.shared.activate(area: activeArea)
                await reloadAfterErase(erasedConversations: [])
                throw DataAreaError.readOnly(path: activeArea.rootURL.path, formatVersion: version)
            }

            let store = secretStore
            let localModelsURL = localModelDirProvider()
            let appGroupModelsURL = appGroupCloudModelsURL()
            let deleteEvaluations = evaluationDeleteHandler

            do {
                if let area = activeArea {
                    try await DataAreaQueue.shared.perform {
                        try eraseDataAreaOnQueue(
                            area,
                            knownConversationIds: erased + sdbConversationIds,
                            knownModelIds: sdbCloudModelIds,
                            knownMCPIds: sdbMCPServerIds,
                            knownTemplateIds: sdbTemplateIds,
                        )
                        DataAreaMigrationCoordinator.shared.markMigrationCompletedAfterEraseOnQueue(for: area)
                    }
                }
                if activeArea?.kind == .iCloud {
                    // Wipe both FlowDown Keychain services across synchronizable and local fallback (Ato Q1 item 4),
                    // leaving unrelated services such as `MCPOAuthStore` untouched.
                    try store.clearAllFlowDownSecrets()
                } else {
                    // Local data area (sync off): clear ONLY local fallback secrets so other synced devices'
                    // synchronizable iCloud Keychain items remain untouched (Ato 5807 High 1).
                    try store.clearLocalFallbackSecrets()
                }
                removeContents(of: localModelsURL)
                if let appGroupModelsURL {
                    removeContents(of: appGroupModelsURL)
                }
                try? deleteEvaluations()
            } catch {
                if let area = activeArea {
                    await ConversationManager.switchDataArea(to: area)
                    await SmallFilesCoordinator.shared.activate(area: area)
                }
                await reloadAfterErase(erasedConversations: erased)
                _ = await DataAreaSyncStatusMonitor.shared.refreshNow()
                throw error
            }

            // Leave `Objects.db` untouched (read-only until 6.1), re-attach managers to the clean active area,
            // and refresh UI lists on the main actor.
            if let area = activeArea {
                await ConversationManager.switchDataArea(to: area)
                await SmallFilesCoordinator.shared.activate(area: area)
            }
            await reloadAfterErase(erasedConversations: erased)
            _ = await DataAreaSyncStatusMonitor.shared.refreshNow()
        }
    }

    @MainActor
    private static func reloadAfterErase(erasedConversations: [Conversation.ID]) {
        ConversationManager.shared.didEraseAllData(erasedConversations: erasedConversations)
        ModelManager.shared.localModels.send(ModelManager.shared.scanLocalModels())
        ModelManager.shared.cloudModels.send(ModelManager.shared.scanCloudModels())
        MCPService.shared.updateFromDatabase()
        MCPService.shared.purgeOrphanedAuthorization()
        MCPService.shared.purgeOrphanedEnabledStates()
        ChatTemplateManager.shared.reloadFromStorage()
    }

    static func deleteICloudData(timeout: Duration = .seconds(60), willReset: Bool = false) async throws {
        guard ConversationSessionManager.usesConversationFile() else {
            try await deleteLegacyCloudKitZone(timeout: timeout)
            return
        }

        try await DataAreaSwitchCoordinator.shared.runSerializedOperation {
            let activeArea = resolveActiveDataArea()
            let wasUsingICloud = activeArea?.kind == .iCloud

            let iCloudRoot: URL?
            if let customProvider = iCloudAreaRootProvider {
                iCloudRoot = customProvider()
            } else if wasUsingICloud, let activeArea {
                iCloudRoot = activeArea.rootURL
            } else {
                iCloudRoot = try? await DataAreaQueue.shared.perform {
                    let env = FDConvDataArea.currentEnvironment(syncEnabled: true)
                    return env.ubiquityContainer?.appendingPathComponent(
                        DataAreaLayout.iCloudFolderName(isDebug: env.isDebug),
                        isDirectory: true,
                    )
                }
            }

            // Fail explicitly BEFORE stopping watchers, clearing active area, or touching Keychain if iCloud is
            // currently inaccessible — never silently report success (Ato 5807 High 2).
            guard let iCloudRoot else {
                throw DataMaintenanceError.iCloudUnavailable
            }

            let previousSelection: Conversation.ID? = if wasUsingICloud {
                await DataAreaSwitchCoordinator.shared.stopActiveSessionsAndWatchers()
            } else {
                nil
            }
            let priorEnvironment: DataAreaEnvironment? = if wasUsingICloud {
                try? await DataAreaQueue.shared.perform {
                    FDConvDataArea.currentEnvironment(syncEnabled: SyncEngine.isSyncEnabled)
                }
            } else {
                nil
            }

            if wasUsingICloud {
                FDConvDataArea.clearActiveArea()
            }

            do {
                try await DataAreaQueue.shared.perform {
                    guard FileManager.default.fileExists(atPath: iCloudRoot.path) else { return }
                    try DataAreaFiles.writing(iCloudRoot, options: .forDeleting) { actual in
                        guard FileManager.default.fileExists(atPath: actual.path) else { return }
                        try FileManager.default.removeItem(at: actual)
                    }
                }
                DataAreaStorageQuotaTracker.shared.clear(forAreaRoot: iCloudRoot)

                // Wipe both FlowDown Keychain services across synchronizable and local fallback (Ato Q1 item 4),
                // leaving `LocalData/` and `MCPOAuthStore` untouched.
                try secretStore.clearAllFlowDownSecrets()

                // Also delete legacy 5.x CloudKit zone (table section 7) directly without spinning up `CKSyncEngine`:
                // treat missing zone / unauthenticated states as already clean so legacy CloudKit never blocks
                // file-based iCloud deletion.
                if let legacyHook = legacyCloudKitDeleteHandler {
                    do {
                        try await legacyHook(timeout)
                    } catch where isBenignLegacyCloudKitDeleteError(error) {
                        Logger.app.infoFile("[DataMaintenance] legacy CloudKit zone already absent or unavailable: \(error)")
                    }
                } else if SyncEngine.isCloudSyncSupported {
                    do {
                        try await deleteLegacyCloudKitZoneDirectly(timeout: timeout)
                    } catch where isBenignLegacyCloudKitDeleteError(error) {
                        Logger.app.infoFile("[DataMaintenance] legacy CloudKit zone already absent or unavailable: \(error)")
                    }
                }
            } catch {
                if wasUsingICloud {
                    await recoverActiveAreaAfterFailedICloudDelete(
                        fallbackArea: activeArea,
                        priorEnvironment: priorEnvironment,
                        preferredSelection: previousSelection,
                    )
                }
                throw error
            }

            if wasUsingICloud, !willReset {
                // Keep the iCloud folder deleted: disable sync and switch cleanly to LocalDataArea so the app stays
                // operational without immediately recreating `<container>/FlowDown/`.
                SyncEngine.setSyncEnabled(false)
                if let next = try? await DataAreaQueue.shared.perform({
                    let directories = try FDConvDataArea.directoriesProvider()
                    let environment = FDConvDataArea.currentEnvironment(syncEnabled: false)
                    return try FDConvDataArea.reopen(environment: environment, directories: directories, post: true)
                }) {
                    await DataAreaSwitchCoordinator.shared.activateArea(next.area)
                } else {
                    await MainActor.run {
                        ConversationManager.shared.scanAll()
                        ModelManager.shared.cloudModels.send(ModelManager.shared.scanCloudModels())
                        MCPService.shared.updateFromDatabase()
                        ChatTemplateManager.shared.reloadFromStorage()
                    }
                }
                _ = await DataAreaSyncStatusMonitor.shared.refreshNow()
            }
        }
    }

    @MainActor
    static func reset() async {
        guard ConversationSessionManager.usesConversationFile() else {
            try? await syncEngine.stopSyncIfNeeded()
            SyncEngine.resetCachedState()
            cleanCaches()
            ConversationManager.shared.clearRichEditorObject()
            resetSettings(defaults: .standard, domain: Bundle.main.bundleIdentifier!)
            removeAppFiles(keeping: [sdb.databaseDir])
            sdb.reset()
            terminateOrInvokeHook()
            return
        }

        await DataAreaSwitchCoordinator.shared.runSerializedOperation {
            await DataAreaSwitchCoordinator.shared.stopActiveSessionsAndWatchers()
            FDConvDataArea.clearActiveArea()
            try? await syncEngine.stopSyncIfNeeded()
            SyncEngine.resetCachedState()
            // Clear ONLY local fallback secrets: NEVER delete synchronizable iCloud Keychain on a local-only reset
            // ("Reset and Delete iCloud Data" clears synchronizable Keychain via `deleteICloudData()` first).
            try? secretStore.clearLocalFallbackSecrets()
            let targets = resetTargetsProvider?()
            if let targets {
                targets.cleanCaches()
            } else {
                cleanCaches()
            }
            await MainActor.run {
                ConversationManager.shared.clearRichEditorObject()
            }
            if let appGroupModelsURL = appGroupCloudModelsURL() {
                removeContents(of: appGroupModelsURL)
            }
            if let targets {
                resetSettings(defaults: targets.defaults, domain: targets.domain)
                removeAppFiles(
                    documents: targets.documents,
                    library: targets.library,
                    temporary: targets.temporary,
                    keeping: [targets.databaseDir],
                )
                targets.sdbReset()
            } else {
                resetSettings(defaults: .standard, domain: Bundle.main.bundleIdentifier!)
                removeAppFiles(keeping: [sdb.databaseDir])
                sdb.reset()
            }
        }
        terminateOrInvokeHook()
    }

    @MainActor
    static func recoverDatabase(
        from candidate: DatabaseRecovery.Candidate,
        recovery: DatabaseRecovery = .main,
        storage: Storage? = nil,
    ) async {
        let activeStorage = storage ?? sdb
        // Legacy `Objects.db` is strictly read-only on 6.0; never schedule a recovery swap or exit (Ato 5846 M1).
        guard !ConversationSessionManager.usesConversationFile(), !activeStorage.isReadOnly else { return }
        try? await syncEngine.stopSyncIfNeeded()
        SyncEngine.resetCachedState()
        recovery.schedule(candidate)
        terminateOrInvokeHook()
    }

    static func resetSettings(defaults: UserDefaults, domain: String) {
        defaults.removePersistentDomain(forName: domain)
        defaults.synchronize()
    }

    static func removeAppFiles(
        documents: [URL] = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask),
        library: [URL] = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask),
        temporary: URL = FileManager.default.temporaryDirectory,
        keeping kept: [URL] = [],
    ) {
        let preferences = library.map { $0.appendingPathComponent("Preferences", isDirectory: true) }
        for directory in documents + library + [temporary] { removeContents(of: directory, keeping: preferences + kept) }
    }

    // MARK: 6.0 Internals

    private static func resolveActiveDataArea() -> (any DataArea)? {
        if let area = SmallFilesCoordinator.shared.activeArea {
            return area
        }
        if let area = FDConvDataArea.activeArea {
            return area
        }
        if let root = FDConvSession.packageRootWithoutWaiting(), let area = DataAreaRegistry.area(containing: root) {
            return area
        }
        return nil
    }

    private static func eraseDataAreaOnQueue(
        _ area: any DataArea,
        knownConversationIds: [String],
        knownModelIds: [String],
        knownMCPIds: [String],
        knownTemplateIds: [String],
    ) throws {
        let nowMs = ConversationTimestamp.milliseconds(of: Date())

        // 1. Conversations: collect real IDs from downloaded packages, in-memory list, and read-only DB overlay,
        //    write deletion markers, and remove downloaded packages (never removing `.icloud` placeholders).
        var conversationIds = Set<String>()
        for id in knownConversationIds {
            let lower = id.lowercased()
            if ConversationDeletion.isValidMarkerConversationId(lower) {
                conversationIds.insert(lower)
            }
        }
        let packageItems = FDConvStore.packageItems(root: area.conversationsURL)
        for item in packageItems where item.status == .downloaded {
            if let headerId = FDConvStore.conversationId(ofPackage: item.url),
               ConversationDeletion.isValidMarkerConversationId(headerId)
            {
                conversationIds.insert(headerId)
            }
        }
        for id in conversationIds.sorted() {
            let markerURL = ConversationDeletion.markerURL(root: area.conversationsURL, conversationId: id)
            try ConversationDeletion.writeMarker(at: markerURL, deletedAt: nowMs)
        }
        for item in packageItems where item.status == .downloaded {
            try DataAreaFiles.remove(item.url)
        }
        removeEmptyDateFolders(in: area.conversationsURL)

        // 2. Small files (`Models/`, `MCP/`, `Templates/`): write deletion markers (including overlaid pre-6.0 DB IDs)
        //    and remove downloaded files (never removing `.icloud` placeholders).
        try eraseSmallFiles(kind: .model, in: area, extraIds: knownModelIds)
        try eraseSmallFiles(kind: .mcp, in: area, extraIds: knownMCPIds)
        try eraseSmallFiles(kind: .template, in: area, extraIds: knownTemplateIds)

        // 3. Clear per-device local state files (`pending-deletions`, `pending-info-edits`, `ReplyDrafts`,
        //    `secret-failures`) without touching `state.json` or `Objects.db`.
        let localFolder = DataAreaRegistry.localFolder(for: area)
            ?? FDConvStore.localStateFolder(forRoot: area.conversationsURL)
        let fm = FileManager.default
        if let localEntries = try? fm.contentsOfDirectory(at: localFolder, includingPropertiesForKeys: nil) {
            for entry in localEntries {
                let name = entry.lastPathComponent
                if name == FDConvStore.pendingDeletionsFileName
                    || name.hasPrefix("\(FDConvStore.pendingDeletionsFileName).corrupt-")
                    || name == PendingConversationEdits.fileName
                    || name.hasPrefix("\(PendingConversationEdits.fileName).corrupt-")
                    || name == LocalSecretFailures.fileName
                    || name.hasPrefix("\(LocalSecretFailures.fileName).corrupt-")
                {
                    try? fm.removeItem(at: entry)
                } else if name == FDConvStore.replyDraftsFolderName {
                    removeContents(of: entry)
                }
            }
        }

        // 3b. Queue pending placeholder deletions for every undownloaded `.icloud` conversation package and
        //     request their download so that once each package downloads, `ConversationDeletion` / the reconciler
        //     immediately writes `Deleted/<realUUID>` and removes the package without resurrecting it
        //     (Ato 5807 High 1).
        let pendingDeletionsFile = FDConvStore.pendingDeletionsURL(root: area.conversationsURL)
        for item in packageItems where item.status == .notDownloaded {
            guard let relPath = FDConvStore.relativePath(ofPackage: item.url, root: area.conversationsURL),
                  !relPath.isEmpty
            else { continue }
            try FDConvStore.addPendingDeletion(.placeholder(package: relPath, deletedAt: nowMs), in: pendingDeletionsFile)
            try? area.startDownloading(item.url)
        }

        // 4. Wipe active root's `index.sqlite` cache so it starts cleanly empty.
        let indexURL = ConversationIndex.defaultFileURL(for: area)
        for suffix in ["", "-wal", "-shm"] {
            let fileURL = URL(fileURLWithPath: indexURL.path + suffix)
            if fm.fileExists(atPath: fileURL.path) {
                try? fm.removeItem(at: fileURL)
            }
        }
    }

    private static func eraseSmallFiles(kind: SmallFileKind, in area: any DataArea, extraIds: [String]) throws {
        var idsByLower: [String: String] = [:]
        for id in extraIds where SmallFileKind.isValidObjectId(id) {
            let lower = id.lowercased()
            if idsByLower[lower] == nil { idsByLower[lower] = id }
        }
        let items = DataAreaItems.list(in: kind.folderURL(in: area))
        for item in items where !item.isDirectory {
            if let parsed = kind.parseFileName(item.name), SmallFileKind.isValidObjectId(parsed) {
                let lower = parsed.lowercased()
                if idsByLower[lower] == nil { idsByLower[lower] = parsed }
            }
        }
        for lower in idsByLower.keys.sorted() {
            if let id = idsByLower[lower] {
                try DataAreaFiles.writeSmallFile(Data(), to: kind.markerURL(in: area, id: id))
            }
        }
        for item in items where !item.isDirectory && item.status == .downloaded {
            guard kind.parseFileName(item.name) != nil else { continue }
            try DataAreaFiles.remove(item.url)
        }
    }

    private static func removeEmptyDateFolders(in conversationsRoot: URL) {
        let fm = FileManager.default
        for month in (try? fm.contentsOfDirectory(at: conversationsRoot, includingPropertiesForKeys: nil)) ?? [] {
            for day in (try? fm.contentsOfDirectory(at: month, includingPropertiesForKeys: nil)) ?? [] {
                _ = rmdir(day.path)
            }
            _ = rmdir(month.path)
        }
    }

    private static func deleteLegacyCloudKitZone(timeout: Duration) async throws {
        let confirmation = ZoneDeletionConfirmation()
        let observer = NotificationCenter.default.addObserver(forName: SyncEngine.ServerDataDeleted, object: nil, queue: nil) { notification in
            if notification.userInfo?["success"] as? Bool == true {
                confirmation.finish(.success(()))
            } else {
                confirmation.finish(.failure(notification.userInfo?["error"] as? Error ?? CKError(.internalError)))
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        try await syncEngine.deleteServerData()
        try await confirmation.wait(timeout: timeout)
    }

    /// Deletes the legacy 5.x `FlowDownSync` CloudKit zone directly via `CKModifyRecordZonesOperation` on the private
    /// CloudKit database without initializing or starting `CKSyncEngine` (step 3, commit 8).
    private static func deleteLegacyCloudKitZoneDirectly(timeout: Duration) async throws {
        let zoneID = LegacyCloudKitPuller.zoneID
        let database = CKContainer(identifier: CloudKitConfig.containerIdentifier).privateCloudDatabase
        let confirmation = ZoneDeletionConfirmation()
        let zoneError = OSAllocatedUnfairLock<Error?>(initialState: nil)

        let operation = CKModifyRecordZonesOperation(recordZonesToSave: nil, recordZoneIDsToDelete: [zoneID])
        operation.qualityOfService = .userInitiated
        operation.perRecordZoneDeleteBlock = { deletedZoneID, result in
            guard deletedZoneID == zoneID else { return }
            if case let .failure(error) = result {
                zoneError.withLock { $0 = error }
            }
        }
        operation.modifyRecordZonesResultBlock = { result in
            let specificError = zoneError.withLock { $0 }
            switch result {
            case .success:
                if let specificError {
                    confirmation.finish(.failure(specificError))
                } else {
                    confirmation.finish(.success(()))
                }
            case let .failure(error):
                confirmation.finish(.failure(specificError ?? error))
            }
        }

        try await withTaskCancellationHandler {
            database.add(operation)
            do {
                try await confirmation.wait(timeout: timeout)
            } catch {
                operation.cancel()
                throw error
            }
        } onCancel: {
            operation.cancel()
            confirmation.finish(.failure(CancellationError()))
        }
    }

    static func isBenignLegacyCloudKitDeleteError(_ error: Error) -> Bool {
        guard let ckError = error as? CKError else { return false }
        switch ckError.code {
        case .zoneNotFound, .unknownItem, .notAuthenticated, .userDeletedZone,
             .badContainer, .accountTemporarilyUnavailable:
            return true
        case .partialFailure:
            if let partial = ckError.partialErrorsByItemID, !partial.isEmpty {
                return partial.values.allSatisfy { isBenignLegacyCloudKitDeleteError($0) }
            }
            return false
        default:
            return false
        }
    }

    private static func recoverActiveAreaAfterFailedICloudDelete(
        fallbackArea: (any DataArea)?,
        priorEnvironment: DataAreaEnvironment?,
        preferredSelection: Conversation.ID?,
    ) async {
        do {
            let recovered = try await DataAreaQueue.shared.perform {
                let directories = try FDConvDataArea.directoriesProvider()
                let environment = priorEnvironment ?? FDConvDataArea.currentEnvironment(syncEnabled: SyncEngine.isSyncEnabled)
                return try FDConvDataArea.reopen(environment: environment, directories: directories, post: true)
            }
            await DataAreaSwitchCoordinator.shared.activateArea(recovered.area, preferredSelection: preferredSelection)
        } catch {
            Logger.app.errorFile("[DataMaintenance] cannot reopen data area after failed iCloud delete: \(error)")
            if let fallbackArea {
                DataAreaRegistry.register(fallbackArea)
                await DataAreaSwitchCoordinator.shared.activateArea(fallbackArea, preferredSelection: preferredSelection)
            }
        }
        _ = await DataAreaSyncStatusMonitor.shared.refreshNow()
    }

    @MainActor
    private static func terminateOrInvokeHook() {
        if let hook = terminationHandler {
            hook()
        } else {
            terminateApplication()
        }
    }
}

enum DataMaintenanceError: LocalizedError {
    case iCloudDeletionTimedOut
    case iCloudUnavailable

    var errorDescription: String? {
        switch self {
        case .iCloudDeletionTimedOut:
            String(localized: "Operation timed out.")
        case .iCloudUnavailable:
            String(localized: "iCloud data cannot be accessed right now. Check your iCloud settings and try again.")
        }
    }
}

private final class ZoneDeletionConfirmation: Sendable {
    private struct State: Sendable {
        var result: Result<Void, Error>?
        var continuation: CheckedContinuation<Void, Error>?
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    func finish(_ outcome: Result<Void, Error>) {
        let continuation = state.withLock { state -> CheckedContinuation<Void, Error>? in
            guard state.result == nil else { return nil }
            state.result = outcome
            defer { state.continuation = nil }
            return state.continuation
        }
        continuation?.resume(with: outcome)
    }

    func wait(timeout: Duration) async throws {
        let timer = Task { [weak self] in
            try await Task.sleep(for: timeout)
            self?.finish(.failure(DataMaintenanceError.iCloudDeletionTimedOut))
        }
        defer { timer.cancel() }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let existing = state.withLock { state -> Result<Void, Error>? in
                if let result = state.result { return result }
                state.continuation = continuation
                return nil
            }
            if let existing { continuation.resume(with: existing) }
        }
    }
}

@MainActor
enum DatabaseShrinkScheduler {
    private static var observers: [NSObjectProtocol] = []
    private static var current: Run?

    static var isInstalled: Bool { !observers.isEmpty }

    static func install() {
        // Legacy `Objects.db` is strictly read-only on 6.0; never schedule database shrink.
        guard !ConversationSessionManager.usesConversationFile(), !sdb.isReadOnly else { return }
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in MainActor.assumeIsolated { begin() } },
            center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { _ in MainActor.assumeIsolated { current?.cancelled.withLock { $0 = true } } },
        ]
    }

    static func resetForTesting() {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        observers = []
        current?.cancelled.withLock { $0 = true }
        if let run = current {
            end(run)
            current = nil
        }
    }

    private static func begin() {
        guard !ConversationSessionManager.usesConversationFile(), !sdb.isReadOnly else { return }
        guard current == nil, !SyncEngine.isSynchronizing, !ConversationSessionManager.shared.hasExecutingSessions else { return }
        let run = Run()
        current = run
        run.backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "DatabaseShrink") {
            run.cancelled.withLock { $0 = true }
            end(run)
        }
        let storage = sdb
        Task.detached(priority: .userInitiated) {
            storage.shrinkIfWorthwhile { !run.cancelled.withLock { $0 } }
            await MainActor.run {
                end(run)
                if current === run { current = nil }
            }
        }
    }

    private static func end(_ run: Run) {
        guard run.backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(run.backgroundTask)
        run.backgroundTask = .invalid
    }

    private final class Run: @unchecked Sendable {
        @MainActor var backgroundTask: UIBackgroundTaskIdentifier = .invalid
        let cancelled = OSAllocatedUnfairLock(initialState: false)
    }
}

nonisolated extension Storage {
    func exportZipFile() -> Result<URL, Error> {
        exportDatabase().flatMap { databaseOutput in
            Result {
                let fm = FileManager.default
                let tempURL = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                try? fm.createDirectory(at: tempURL, withIntermediateDirectories: true)
                let formatter = DateFormatter()
                formatter.dateFormat = "yyyy-MM-dd HH-mm-ss"
                formatter.locale = Locale(identifier: "en_US_POSIX")
                let name = String(format: String(localized: "Exported Database %@"), formatter.string(from: Date()))
                let zipURL = tempURL.appendingPathComponent(name).appendingPathExtension("zip")
                try fm.zipItem(at: databaseOutput, to: zipURL, shouldKeepParent: false)
                try? fm.removeItem(at: databaseOutput)
                return zipURL
            }
        }
    }
}
