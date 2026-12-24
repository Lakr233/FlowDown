import Digger
import Foundation
import Logger
import os
import Storage
import UIKit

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
        let legacyDatabaseReset: @Sendable () -> Void

        init(
            documents: [URL],
            library: [URL],
            temporary: URL,
            databaseDir: URL,
            defaults: UserDefaults,
            domain: String,
            cleanCaches: @escaping @Sendable () -> Void = { DataMaintenance.cleanCaches() },
            legacyDatabaseReset: @escaping @Sendable () -> Void,
        ) {
            self.documents = documents
            self.library = library
            self.temporary = temporary
            self.databaseDir = databaseDir
            self.defaults = defaults
            self.domain = domain
            self.cleanCaches = cleanCaches
            self.legacyDatabaseReset = legacyDatabaseReset
        }
    }

    private struct Hooks {
        var secretStore: SecretStore = .shared
        var appGroupCloudModelsURL: @Sendable () -> URL? = { AppGroup.sharedCloudModelsURL }
        var localModelDirProvider: @Sendable () -> URL = { ModelManager.shared.localModelDir }
        var localModelDownloadTempDirProvider: @Sendable () -> URL = { ModelManager.shared.localModelDownloadTempDir }
        var evaluationDeleteHandler: @Sendable () throws -> Void = { try EvaluationSessionManager.shared.deleteAll() }
        var iCloudAreaRootProvider: (@Sendable () -> URL?)?
        var resetTargetsProvider: (@Sendable () -> ResetTargets)?
        var terminationHandler: (@MainActor () -> Void)?
    }

    private static let hooks = OSAllocatedUnfairLock(initialState: Hooks())
    /// The iCloud data area `deleteICloudData(willReset: true)` deleted, for the `reset()` that follows.
    private static let deletedICloudArea = OSAllocatedUnfairLock<String?>(initialState: nil)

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

    static var localModelDownloadTempDirProvider: @Sendable () -> URL {
        get { hooks.withLock { $0.localModelDownloadTempDirProvider } }
        set { hooks.withLock { $0.localModelDownloadTempDirProvider = newValue } }
    }

    static var evaluationDeleteHandler: @Sendable () throws -> Void {
        get { hooks.withLock { $0.evaluationDeleteHandler } }
        set { hooks.withLock { $0.evaluationDeleteHandler = newValue } }
    }

    static var iCloudAreaRootProvider: (@Sendable () -> URL?)? {
        get { hooks.withLock { $0.iCloudAreaRootProvider } }
        set { hooks.withLock { $0.iCloudAreaRootProvider = newValue } }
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
        removeTemporaryContents(in: FileManager.default.temporaryDirectory)
        HubModelDownloader.removeUnfinishedDownloads(in: localModelDownloadTempDirProvider())
        ConversationManager.shared.removeAllEditorObjects()
    }

    /// Clears `directory` while preserving symlinks, explicitly `kept` URLs, and any active
    /// `LegacySQLiteReader` private WAL/journal snapshot folders so Clean Up during an active
    /// background migration never deletes an in-use snapshot copy.
    static func removeTemporaryContents(
        in directory: URL = FileManager.default.temporaryDirectory,
        keeping kept: [URL] = [],
    ) {
        let protectedSnapshots = LegacySQLiteReader.activeSnapshotDirectoryNames.map {
            directory.appendingPathComponent($0, isDirectory: true)
        }
        removeContents(of: directory, keeping: kept + protectedSnapshots)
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
        try await DataAreaSwitchCoordinator.shared.runSerializedOperation {
            await DataAreaMigrationCoordinator.shared.stopAndWait()
            var activeArea = resolveActiveDataArea()
            if activeArea == nil {
                activeArea = try await DataAreaQueue.shared.perform {
                    try FDConvDataArea.prepare().area
                }
            }
            // Before anything goes: nothing can be erased there.
            if let activeArea, case let .readOnly(version) = activeArea.access {
                throw DataAreaError.readOnly(path: activeArea.rootURL.path, formatVersion: version)
            }
            await FilesRequestRunner.shared.wipe()
            defer { FilesCopyKeeper.shared.resume() }
            let erased = await ConversationManager.shared.endAllRepliesBeforeErase()
            let oldDatabase = DataAreaMigrationCoordinator.shared.oldDatabaseToErase(for: activeArea)
            let legacyConversationIds = oldDatabase.conversationList().map(\.id)
            let legacyCloudModelIds = oldDatabase.cloudModelList().map(\.objectId)
            let legacyMCPServerIds = oldDatabase.modelContextServerList().map(\.objectId)
            let legacyTemplateIds = oldDatabase.templateList().map(\.objectId)

            await MainActor.run {
                ChatSelection.shared.select(.none)
                // Until everything is erased, which takes the drafts with it.
                ConversationSessionManager.shared.closeAndInvalidateAllSessions(keepingDrafts: true)
            }
            await ConversationManager.shared.files.resetAndStopReconciler()
            await SmallFilesCoordinator.shared.deactivate()
            await DataAreaQueue.drainAllQueues()

            if let activeArea, case let .readOnly(version) = activeArea.access {
                await ConversationManager.switchDataArea(to: activeArea)
                await SmallFilesCoordinator.shared.activate(area: activeArea)
                await reloadAfterErase(erasedConversations: [], isErased: false)
                throw DataAreaError.readOnly(path: activeArea.rootURL.path, formatVersion: version)
            }

            let store = secretStore
            let localModelsURL = localModelDirProvider()
            let localModelDownloadsURL = localModelDownloadTempDirProvider()
            let appGroupModelsURL = appGroupCloudModelsURL()
            let deleteEvaluations = evaluationDeleteHandler

            do {
                if let area = activeArea {
                    try await DataAreaQueue.shared.perform {
                        let takeBackEndOfPull = try DataAreaMigrationCoordinator.shared.endLegacyPullBeforeEraseOnQueue(for: area)
                        var takeBackErasedMark = {}
                        var isAnythingErased = false
                        do {
                            // Before the first file goes: when the app is closed halfway, or the rest cannot be erased, what is
                            // gone would come back from the old database once sync is on.
                            takeBackErasedMark = try DataAreaMigrationCoordinator.shared.markOldDatabaseErasedOnQueue(for: area)
                            // What waits to go into iCloud goes first: when the app is closed halfway, the next launch would put
                            // it there. On this device it goes with the rest, and what is left is known to wait until then.
                            if area.kind == .iCloud {
                                try DataAreaSwitchCoordinator.shared.eraseWaitingMoveOnQueue(for: area) { isAnythingErased = true }
                            }
                            try eraseDataAreaOnQueue(
                                area,
                                knownConversationIds: erased + legacyConversationIds,
                                knownModelIds: legacyCloudModelIds,
                                knownMCPIds: legacyMCPServerIds,
                                knownTemplateIds: legacyTemplateIds,
                            ) { isAnythingErased = true }
                            if area.kind == .local { try DataAreaSwitchCoordinator.shared.eraseWaitingMoveOnQueue(for: area) }
                        } catch {
                            // Everything is still there, and so is what only the old database or the previous iCloud has.
                            if !isAnythingErased {
                                takeBackErasedMark()
                                takeBackEndOfPull()
                            }
                            throw error
                        }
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
                HubModelDownloader.removeUnfinishedDownloads(in: localModelDownloadsURL)
                if let appGroupModelsURL {
                    removeContents(of: appGroupModelsURL)
                }
                try? deleteEvaluations()
            } catch {
                if let area = activeArea {
                    await ConversationManager.switchDataArea(to: area)
                    await SmallFilesCoordinator.shared.activate(area: area)
                }
                await reloadAfterErase(erasedConversations: erased, isErased: false)
                // Goes on with what was stopped above, as the next launch would.
                if let area = activeArea { DataAreaMigrationCoordinator.shared.handleActiveAreaChanged(to: area) }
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
            await forgetModelsAndServers(models: { _ in true }, servers: { _ in true })
            #if !targetEnvironment(macCatalyst)
                SharedFilesDomain.signalChanges()
            #endif
            _ = await DataAreaSyncStatusMonitor.shared.refreshNow()
        }
    }

    @MainActor
    private static func reloadAfterErase(erasedConversations: [Conversation.ID], isErased: Bool = true) {
        ConversationManager.shared.didEraseAllData(erasedConversations: erasedConversations, keepsUnsent: !isErased)
        ModelManager.shared.localModels.send(ModelManager.shared.scanLocalModels())
        ModelManager.shared.cloudModels.send(ModelManager.shared.scanCloudModels())
        MCPService.shared.updateFromDatabase()
        MCPService.shared.purgeOrphanedAuthorization()
        MCPService.shared.purgeOrphanedEnabledStates()
        ChatTemplateManager.shared.reloadFromStorage()
    }

    /// The default model, which servers are on and their sign-ins belong to this device: nothing else forgets them when the
    /// files are deleted without deletion markers. `models` and `servers` get lowercased ids.
    private static func forgetModelsAndServers(
        models: @escaping @Sendable (String) -> Bool,
        servers: @Sendable (String) -> Bool,
    ) async {
        MCPService.shared.forgetServers(where: servers)
        await MainActor.run {
            MCPService.shared.syncEnabledStateFromStore()
            let defaultModel = ModelManager.ModelIdentifier.defaultModelForConversation
            if ModelManager.shared.isFileModel(defaultModel), models(defaultModel.lowercased()) {
                ModelManager.shared.clearDefaultModel(ifDeleted: defaultModel)
            }
        }
    }

    /// Lowercased ids of the models or servers under `root`, also those that are not downloaded.
    private static func smallFileIds(_ kind: SmallFileKind, inAreaAt root: URL) throws -> Set<String> {
        let folder = kind.folderURL(in: LocalDataArea(rootURL: root, versions: FDConvDataArea.versionProviderFactory()))
        guard FileManager.default.fileExists(atPath: folder.path) else { return [] }
        return try Set(DataAreaItems.contents(of: folder).compactMap { kind.parseFileName($0.name)?.lowercased() })
    }

    static func deleteICloudData(willReset: Bool = false) async throws {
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

            await FilesRequestRunner.shared.wipe()
            defer { FilesCopyKeeper.shared.resume() }
            let previousSelection: Conversation.ID? = if wasUsingICloud {
                await DataAreaSwitchCoordinator.shared.stopActiveSessionsAndWatchers()
            } else {
                nil
            }
            let priorEnvironment: DataAreaEnvironment? = if wasUsingICloud {
                try? await DataAreaQueue.shared.perform {
                    FDConvDataArea.currentEnvironment(syncEnabled: SyncSettings.isSyncEnabled)
                }
            } else {
                nil
            }

            let iCloudIdentity = wasUsingICloud
                ? activeArea?.identity
                : FDConvDataArea.accountToken.map(DataAreaChooser.identity(token:))
            let iCloudToken = FDConvDataArea.activeResult?.state.ubiquityIdentityToken
            if wasUsingICloud {
                FDConvDataArea.clearActiveArea()
            }

            let deleted: (models: Set<String>, servers: Set<String>) = await (try? DataAreaQueue.shared.perform {
                try (models: smallFileIds(.model, inAreaAt: iCloudRoot), servers: smallFileIds(.mcp, inAreaAt: iCloudRoot))
            }) ?? (models: [], servers: [])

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
                // leaving `LocalData/` untouched.
                // Never delete the legacy 5.x CloudKit zone (`FlowDownSync`) from 6.0 so devices still running 5.x
                // keep their sync history 100% intact.
                try secretStore.clearAllFlowDownSecrets()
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

            if willReset {
                deletedICloudArea.withLock { $0 = iCloudIdentity }
                // One that goes on before `reset()` would make the deleted folder again.
                DataAreaMigrationCoordinator.shared.endSession()
            }
            if wasUsingICloud, !willReset {
                // Keep the iCloud folder deleted: disable sync and switch cleanly to LocalDataArea so the app stays
                // operational without immediately recreating `<container>/FlowDown/`.
                SyncSettings.setSyncEnabled(false)
                BackgroundSyncCoordinator.shared.cancelAllPendingTasks(reason: "iCloud data deleted")
                // What had not gone into iCloud yet is not deleted with it, but used on this device again.
                if let iCloudIdentity, let directories = try? await DataAreaQueue.shared.perform({ try FDConvDataArea.directoriesProvider() }) {
                    await DataAreaSwitchCoordinator.shared.forgetMove(to: iCloudIdentity, token: iCloudToken, directories: directories)
                }
                if let next = try? await DataAreaQueue.shared.perform({
                    let directories = try FDConvDataArea.directoriesProvider()
                    let environment = FDConvDataArea.currentEnvironment(syncEnabled: false)
                    return try FDConvDataArea.reopen(environment: environment, directories: directories, post: true)
                }) {
                    await DataAreaSwitchCoordinator.shared.activateArea(next.area)
                } else {
                    ConversationManager.shared.files.stopHoldingList()
                    await MainActor.run {
                        ConversationManager.shared.scanAll()
                        ModelManager.shared.cloudModels.send(ModelManager.shared.scanCloudModels())
                        MCPService.shared.updateFromDatabase()
                        ChatTemplateManager.shared.reloadFromStorage()
                    }
                }
                _ = await DataAreaSyncStatusMonitor.shared.refreshNow()
            }

            // What is also in `LocalData/`, or in the 5.x data that is shown until it is moved, is still there.
            // When that cannot be told, nothing is forgotten.
            let kept: (models: Set<String>, servers: Set<String>)? = try? await DataAreaQueue.shared.perform {
                let root = try FDConvDataArea.directoriesProvider().localData
                return try (models: smallFileIds(.model, inAreaAt: root), servers: smallFileIds(.mcp, inAreaAt: root))
            }
            guard let kept else { return }
            var shownModels: Set<String> = []
            var shownServers: Set<String> = []
            if !willReset {
                shownModels = await MainActor.run { Set(ModelManager.shared.cloudModels.value.map { $0.id.lowercased() }) }
                shownServers = await MainActor.run { Set(MCPService.shared.servers.value.map { $0.id.lowercased() }) }
            }
            let goneModels = deleted.models.subtracting(kept.models).subtracting(shownModels)
            let goneServers = deleted.servers.subtracting(kept.servers).subtracting(shownServers)
            await forgetModelsAndServers(
                models: { goneModels.contains($0) },
                servers: { goneServers.contains($0) },
            )
        }
    }

    @MainActor
    static func reset() async {
        await DataAreaSwitchCoordinator.shared.runSerializedOperation {
            await DataAreaSwitchCoordinator.shared.stopActiveSessionsAndWatchers()
            DataAreaMigrationCoordinator.shared.endSession()
            await FilesRequestRunner.shared.wipe()
            BackgroundSyncCoordinator.shared.cancelAllPendingTasks(reason: "app reset")
            FDConvDataArea.clearActiveArea()
            // Clear ONLY local fallback secrets: NEVER delete synchronizable iCloud Keychain on a local-only reset
            // ("Reset and Delete iCloud Data" clears synchronizable Keychain via `deleteICloudData()` first).
            try? secretStore.clearLocalFallbackSecrets()
            MCPService.shared.forgetServers { _ in true }
            let local = try? FDConvDataArea.directoriesProvider().local
            let pulledHistories = pulledHistoriesToKeep(local: local)
            // Right after the files are gone: the app may be closed at any time.
            let keepPulledHistories = {
                guard let local, let pulledHistories else { return }
                do {
                    try OldDatabaseRecordStore.update(at: local.appendingPathComponent(OldDatabaseRecordStore.fileName)) {
                        $0.pulledHistories = pulledHistories
                    }
                } catch {
                    Logger.app.errorFile("[DataMaintenance] cannot keep that the old iCloud history was read: \(error)")
                }
            }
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
            // The old database first: when the app is closed halfway, the next launch would move all of it again.
            if let targets {
                AppEnvironment.current.legacyDatabase.close()
                targets.legacyDatabaseReset()
                resetSettings(defaults: targets.defaults, domain: targets.domain)
                removeAppFiles(
                    documents: targets.documents,
                    library: targets.library,
                    temporary: targets.temporary,
                    keeping: [targets.databaseDir],
                )
                keepPulledHistories()
            } else {
                let legacyDatabaseDir = AppEnvironment.current.legacyDatabase.databaseDir
                AppEnvironment.current.legacyDatabase.close()
                try? FileManager.default.removeItem(at: legacyDatabaseDir)
                resetSettings(defaults: .standard, domain: Bundle.main.bundleIdentifier!)
                removeAppFiles(keeping: [legacyDatabaseDir])
                keepPulledHistories()
                #if !targetEnvironment(macCatalyst)
                    if let containerURL = FileProviderBridgeContract.appGroupContainerURL() {
                        removeContents(of: FileProviderBridgeContract.sharedLocalDataURL(containerURL: containerURL))
                        removeContents(of: FileProviderBridgeContract.sharedLocalModelsURL(containerURL: containerURL))
                        removeContents(of: FileProviderBridgeContract.stateDirectoryURL(containerURL: containerURL))
                    }
                    SharedFilesDomain.signalChanges()
                #endif
            }
        }
        terminateOrInvokeHook()
    }

    /// After "Reset and Delete iCloud Data", turning sync on must not read the 5.x history, which stays in iCloud for the
    /// devices that still use it, back into what was deleted. Nil for a plain reset, which starts like a new install.
    private static func pulledHistoriesToKeep(local: URL?) -> [String: Int64]? {
        let deleted = deletedICloudArea.withLock { identity in
            defer { identity = nil }
            return identity
        }
        guard let deleted, let local else { return nil }
        return MigrationStateStore.read(from: local.appendingPathComponent(MigrationStateStore.fileName))
            .legacyPullCompletions(afterDeleting: deleted, atMs: ConversationTimestamp.milliseconds(of: Date()))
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
        didErase: () -> Void,
    ) throws {
        let nowMs = ConversationTimestamp.milliseconds(of: Date())

        // A marker written here deletes the item in iCloud as soon as sync is on, on every device. With sync off, only what is
        // on this device is erased. The markers of what was deleted by itself stay in either case.
        let writesMarkers = area.kind == .iCloud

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
        for id in conversationIds.sorted() where writesMarkers {
            let markerURL = ConversationDeletion.markerURL(root: area.conversationsURL, conversationId: id)
            try ConversationDeletion.writeMarker(at: markerURL, deletedAt: nowMs)
            didErase()
        }
        for item in packageItems where item.status == .downloaded {
            try DataAreaFiles.remove(item.url)
            didErase()
        }
        removeEmptyDateFolders(in: area.conversationsURL)

        // 2. Small files (`Models/`, `MCP/`, `Templates/`): write deletion markers (including overlaid pre-6.0 DB IDs)
        //    and remove downloaded files (never removing `.icloud` placeholders).
        try eraseSmallFiles(kind: .model, in: area, extraIds: knownModelIds, didErase: didErase)
        try eraseSmallFiles(kind: .mcp, in: area, extraIds: knownMCPIds, didErase: didErase)
        try eraseSmallFiles(kind: .template, in: area, extraIds: knownTemplateIds, didErase: didErase)

        // 3. Clear per-device local state files (`pending-deletions`, `pending-info-edits`, `ReplyDrafts`,
        //    `secret-failures`) without touching `state.json` or `Objects.db`.
        let localFolder = DataAreaRegistry.localFolder(for: area)
            ?? FDConvStore.localStateFolder(forRoot: area.conversationsURL)
        let fm = FileManager.default
        PendingConversationEdits.forgetUnstored(in: PendingConversationEdits.fileURL(root: area.conversationsURL))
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

    private static func eraseSmallFiles(kind: SmallFileKind, in area: any DataArea, extraIds: [String], didErase: () -> Void) throws {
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
        for lower in idsByLower.keys.sorted() where area.kind == .iCloud {
            if let id = idsByLower[lower] {
                try DataAreaFiles.writeSmallFile(Data(), to: kind.markerURL(in: area, id: id))
                didErase()
            }
        }
        for item in items where !item.isDirectory && item.status == .downloaded {
            guard kind.parseFileName(item.name) != nil else { continue }
            try DataAreaFiles.remove(item.url)
            didErase()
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

    private static func recoverActiveAreaAfterFailedICloudDelete(
        fallbackArea: (any DataArea)?,
        priorEnvironment: DataAreaEnvironment?,
        preferredSelection: Conversation.ID?,
    ) async {
        do {
            let recovered = try await DataAreaQueue.shared.perform {
                let directories = try FDConvDataArea.directoriesProvider()
                let environment = priorEnvironment ?? FDConvDataArea.currentEnvironment(syncEnabled: SyncSettings.isSyncEnabled)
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
    case iCloudUnavailable

    var errorDescription: String? {
        switch self {
        case .iCloudUnavailable:
            String(localized: "iCloud data cannot be accessed right now. Check your iCloud settings and try again.")
        }
    }
}
