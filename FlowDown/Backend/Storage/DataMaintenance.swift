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
        var appGroupSubscriptionAccountsURL: @Sendable () -> URL? = { AppGroup.sharedSubscriptionAccountsURL }
        var appGroupSubscriptionLocksURL: @Sendable () -> URL? = { AppGroup.sharedSubscriptionLocksURL }
        var appGroupKeyboardURL: @Sendable () -> URL? = { AppGroup.sharedKeyboardDirectoryURL }
        var appGroupKeyboardDefaults: @Sendable () -> UserDefaults? = { AppGroup.sharedDefaults }
        var localModelDirProvider: @Sendable () -> URL = { ModelManager.shared.localModelDir }
        var localModelDownloadTempDirProvider: @Sendable () -> URL = { ModelManager.shared.localModelDownloadTempDir }
        var evaluationDeleteHandler: @Sendable (_ notNewerThan: Int64?) throws -> Void = { try EvaluationSessionManager.shared.deleteAll(notNewerThan: $0) }
        var setAsideDatabasesFolder: @Sendable () -> URL = { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first! }
        var iCloudAreaRootProvider: (@Sendable () -> URL?)?
        var resetTargetsProvider: (@Sendable () -> ResetTargets)?
        var terminationHandler: (@MainActor () -> Void)?
        var deletedICloudArea: String?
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

    static var appGroupSubscriptionAccountsURL: @Sendable () -> URL? {
        get { hooks.withLock { $0.appGroupSubscriptionAccountsURL } }
        set { hooks.withLock { $0.appGroupSubscriptionAccountsURL = newValue } }
    }

    static var appGroupSubscriptionLocksURL: @Sendable () -> URL? {
        get { hooks.withLock { $0.appGroupSubscriptionLocksURL } }
        set { hooks.withLock { $0.appGroupSubscriptionLocksURL = newValue } }
    }

    static var appGroupKeyboardURL: @Sendable () -> URL? {
        get { hooks.withLock { $0.appGroupKeyboardURL } }
        set { hooks.withLock { $0.appGroupKeyboardURL = newValue } }
    }

    static var appGroupKeyboardDefaults: @Sendable () -> UserDefaults? {
        get { hooks.withLock { $0.appGroupKeyboardDefaults } }
        set { hooks.withLock { $0.appGroupKeyboardDefaults = newValue } }
    }

    static var localModelDirProvider: @Sendable () -> URL {
        get { hooks.withLock { $0.localModelDirProvider } }
        set { hooks.withLock { $0.localModelDirProvider = newValue } }
    }

    static var localModelDownloadTempDirProvider: @Sendable () -> URL {
        get { hooks.withLock { $0.localModelDownloadTempDirProvider } }
        set { hooks.withLock { $0.localModelDownloadTempDirProvider = newValue } }
    }

    static var evaluationDeleteHandler: @Sendable (_ notNewerThan: Int64?) throws -> Void {
        get { hooks.withLock { $0.evaluationDeleteHandler } }
        set { hooks.withLock { $0.evaluationDeleteHandler = newValue } }
    }

    static var setAsideDatabasesFolder: @Sendable () -> URL {
        get { hooks.withLock { $0.setAsideDatabasesFolder } }
        set { hooks.withLock { $0.setAsideDatabasesFolder = newValue } }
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

    /// The iCloud data area `deleteICloudData(willReset: true)` deleted, for the `reset()` that follows, also in a later launch.
    static var deletedICloudArea: String? {
        get { hooks.withLock { $0.deletedICloudArea } }
        set { hooks.withLock { $0.deletedICloudArea = newValue } }
    }

    /// Says that "Reset and Delete iCloud Data" is not finished. In `Library/` itself: it goes last (`reset`).
    static var unfinishedResetURL: URL {
        let library = resetTargetsProvider?().library ?? FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)
        return library[0].appendingPathComponent("unfinished-reset", isDirectory: false)
    }

    static func forgetUnfinishedReset() {
        try? FileManager.default.removeItem(at: unfinishedResetURL)
    }

    static func resetHooksForTesting() {
        hooks.withLock { $0 = Hooks() }
    }

    @MainActor
    static func cleanUp() {
        cleanCaches()
        LargeTextAttachmentStaging.removeAll()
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

    /// `notNewerThan`: only what was there at that time, and nothing in it was written since.
    static func removeContents(of directory: URL, keeping kept: [URL] = [], notNewerThan time: Int64? = nil) {
        let fm = FileManager.default
        let keptPaths = Set(kept.map(\.standardizedFileURL.path))
        for item in (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isSymbolicLinkKey])) ?? []
            where !keptPaths.contains(item.standardizedFileURL.path)
        {
            if (try? item.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true { continue }
            if let time, isNewer(item, than: time) { continue }
            try? fm.removeItem(at: item)
        }
    }

    /// Whether the file, or anything in the folder, was written after `time`.
    private static func isNewer(_ item: URL, than time: Int64) -> Bool {
        if EraseRecord.isNewer(item, than: time) { return true }
        let inside = FileManager.default.enumerator(at: item, includingPropertiesForKeys: [.creationDateKey, .contentModificationDateKey])
        return inside?.contains { ($0 as? URL).map { EraseRecord.isNewer($0, than: time) } ?? false } ?? false
    }

    static func eraseAllData() async throws {
        try await DataEraser.shared.eraseEverything()
    }

    /// Only for "Erase All Data". Goes on after an error, and returns the first.
    static func deleteSetAsideDatabases(named names: Set<String>) -> Error? {
        // The app may have been closed while it read a copy of one.
        LegacySQLiteReader.removeStaleSnapshots()
        var failure: Error?
        for database in SetAsideDatabase.all(in: setAsideDatabasesFolder()) where names.contains(database.directory.lastPathComponent) {
            do {
                try FileManager.default.removeItem(at: database.directory)
            } catch {
                Logger.app.errorFile("[DataMaintenance] cannot delete \(database.directory.lastPathComponent): \(error.logCode)")
                failure = failure ?? error
            }
        }
        return failure
    }

    @MainActor
    static func reloadAfterErase(erasedConversations: [Conversation.ID]) {
        ConversationManager.shared.didEraseAllData(erasedConversations: erasedConversations)
        ModelManager.shared.localModels.send(ModelManager.shared.scanLocalModels())
        ModelManager.shared.cloudModels.send(ModelManager.shared.scanCloudModels())
        MCPService.shared.updateFromDatabase()
        MCPService.shared.purgeOrphanedAuthorization()
        MCPService.shared.purgeOrphanedEnabledStates()
        ChatTemplateManager.shared.reloadFromStorage()
    }

    /// The default model, which servers are on, their sign-ins and those to subscriptions belong to this device: nothing else
    /// forgets them when the files are deleted without deletion markers. All ids are lowercased.
    static func forgetModelsAndServers(
        models: @escaping @Sendable (String) -> Bool,
        servers: @Sendable (String) -> Bool,
        accounts: Set<String>,
    ) async {
        MCPService.shared.forgetServers(where: servers)
        await MainActor.run {
            SubscriptionAccountStore.shared.didErase(accounts)
            MCPService.shared.syncEnabledStateFromStore()
            let defaultModel = ModelManager.ModelIdentifier.defaultModelForConversation
            if ModelManager.shared.isFileModel(defaultModel), models(defaultModel.lowercased()) {
                ModelManager.shared.clearDefaultModel(ifDeleted: defaultModel)
            }
        }
    }

    /// Lowercased ids of what this device keeps something for, also of files that are not downloaded.
    private struct DeviceItemIds {
        var models: Set<String> = []
        var servers: Set<String> = []
        var accounts: Set<String> = []

        init() {}

        init(inAreaAt root: URL) throws {
            models = try Self.ids(.model, inAreaAt: root)
            servers = try Self.ids(.mcp, inAreaAt: root)
            accounts = try Self.ids(.managedModel, inAreaAt: root)
        }

        private static func ids(_ kind: SmallFileKind, inAreaAt root: URL) throws -> Set<String> {
            let folder = kind.folderURL(in: LocalDataArea(rootURL: root, versions: FDConvDataArea.versionProviderFactory()))
            guard FileManager.default.fileExists(atPath: folder.path) else { return [] }
            return try Set(DataAreaItems.contents(of: folder).compactMap { kind.parseFileName($0.name)?.lowercased() })
        }
    }

    /// `account`: the one that was signed in when the person asked for it.
    static func deleteICloudData(willReset: Bool = false, account: Data? = FDConvDataArea.accountToken) async throws {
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

            let deleted = await (try? DataAreaQueue.shared.perform { try DeviceItemIds(inAreaAt: iCloudRoot) }) ?? DeviceItemIds()

            do {
                try await DataAreaQueue.shared.perform {
                    // It can be another one by now: this waits for its turn, and for replies to stop.
                    guard DataAreaAccountIdentity.tokensEqual(account, FDConvDataArea.accountToken) else { throw DataMaintenanceError.iCloudUnavailable }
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
                // Else the accounts in `LocalData/` are used on, with their sign-ins.
                if willReset { SubscriptionAccountStore.eraseCredentials() }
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
                deletedICloudArea = iCloudIdentity
                await ICloudResetRun.shared.noteICloudDeleted()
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
            let kept = try? await DataAreaQueue.shared.perform { try DeviceItemIds(inAreaAt: FDConvDataArea.directoriesProvider().localData) }
            guard let kept else { return }
            var shown = DeviceItemIds()
            if !willReset {
                shown.models = await MainActor.run { Set(ModelManager.shared.cloudModels.value.map { $0.id.lowercased() }) }
                shown.servers = await MainActor.run { Set(MCPService.shared.servers.value.map { $0.id.lowercased() }) }
                shown.accounts = Set(SubscriptionAccountStore.shared.files.map { $0.objectId.lowercased() })
            }
            let goneModels = deleted.models.subtracting(kept.models).subtracting(shown.models)
            let goneServers = deleted.servers.subtracting(kept.servers).subtracting(shown.servers)
            await forgetModelsAndServers(
                models: { goneModels.contains($0) },
                servers: { goneServers.contains($0) },
                accounts: deleted.accounts.subtracting(kept.accounts).subtracting(shown.accounts),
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
            SubscriptionAccountStore.eraseCredentials()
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
                    Logger.app.errorFile("[DataMaintenance] cannot keep that the old iCloud history was read: \(error.logCode)")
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
            if let appGroupSubscriptionAccounts = appGroupSubscriptionAccountsURL() {
                removeContents(of: appGroupSubscriptionAccounts)
            }
            if let appGroupSubscriptionLocks = appGroupSubscriptionLocksURL() {
                removeContents(of: appGroupSubscriptionLocks)
            }
            if let appGroupKeyboard = appGroupKeyboardURL() {
                removeContents(of: appGroupKeyboard)
            }
            KeyboardPreferences.reset(in: appGroupKeyboardDefaults())
            // The old database first: when the app is closed halfway, the next launch would move all of it again.
            if let targets {
                AppEnvironment.current.legacyDatabase.close()
                targets.legacyDatabaseReset()
                resetSettings(defaults: targets.defaults, domain: targets.domain)
                removeAppFiles(
                    documents: targets.documents,
                    library: targets.library,
                    temporary: targets.temporary,
                    keeping: [targets.databaseDir, unfinishedResetURL],
                )
                keepPulledHistories()
            } else {
                let legacyDatabaseDir = AppEnvironment.current.legacyDatabase.databaseDir
                AppEnvironment.current.legacyDatabase.close()
                try? FileManager.default.removeItem(at: legacyDatabaseDir)
                resetSettings(defaults: .standard, domain: Bundle.main.bundleIdentifier!)
                removeAppFiles(keeping: [legacyDatabaseDir, unfinishedResetURL])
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
            forgetUnfinishedReset()
        }
        terminateOrInvokeHook()
    }

    /// After "Reset and Delete iCloud Data", turning sync on must not read the 5.x history, which stays in iCloud for the
    /// devices that still use it, back into what was deleted. Nil for a plain reset, which starts like a new install.
    private static func pulledHistoriesToKeep(local: URL?) -> [String: Int64]? {
        defer { deletedICloudArea = nil }
        guard let deletedICloudArea, let local else { return nil }
        return MigrationStateStore.read(from: local.appendingPathComponent(MigrationStateStore.fileName))
            .legacyPullCompletions(afterDeleting: deletedICloudArea, atMs: ConversationTimestamp.milliseconds(of: Date()))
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

    static func resolveActiveDataArea() -> (any DataArea)? {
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
            Logger.app.errorFile("[DataMaintenance] cannot reopen data area after failed iCloud delete: \(error.logCode)")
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
    /// Sync stays on: with it off, what is copied from iCloud would be taken for what is still to be erased on this device.
    case notErasedYet

    var errorDescription: String? {
        switch self {
        case .iCloudUnavailable:
            String(localized: "iCloud data cannot be accessed right now. Check your iCloud settings and try again.")
        case .notErasedYet:
            String(localized: "Some data on this device could not be erased yet, so iCloud Sync stays on. Try again later.")
        }
    }
}
