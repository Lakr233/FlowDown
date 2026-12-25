import CloudKit
import Combine
@preconcurrency @testable import FlowDown
import Foundation
import OrderedCollections
import os
@testable import Storage
import Testing

/// A device for the tests about keys, old 5.x data and tool servers. Its files are in a `DataAreaSandbox`, its Keychain is
/// `FakeKeychainBackend`, its sign-ins are in memory. No real Keychain, no real iCloud.
@MainActor
final class SyncedDevice {
    struct Account: Sendable {
        /// `nil`: iCloud Drive cannot be used.
        var container: URL?
        /// `nil`: signed out.
        var token: Data?
    }

    /// A 5.x CloudKit history that is not there.
    private struct NoHistory: LegacyCloudKitPulling {
        func pull(sinceChangeToken _: Data?, force _: Bool, timeout _: TimeInterval) async -> LegacyCloudKitPullResult { .skipped }
    }

    let sandbox: DataAreaSandbox
    let keychain: FakeKeychainBackend
    let secretStore: SecretStore
    let signIns = MCPOAuthMemoryStore()
    let account: OSAllocatedUnfairLock<Account>
    let containerB: URL
    private let puller: (any LegacyCloudKitPulling)?

    private var legacyReader: LegacySQLiteReader
    private let previousEnvironment: AppEnvironment.Container?
    private let enabledDefaults: UserDefaults
    private let enabledSuite: String

    private let origRootSource = FDConvSession.packageRootSource
    private let origPrepare = ConversationManager.prepareDataAreaAtLaunch
    private let origSync = SyncSettings.isSyncEnabled
    private let origGuide = ConversationManager.shouldShowGuideMessage
    private let origModelSecrets = ModelManager.shared.secretStore
    private let origMCPSecrets = MCPService.shared.secretStore
    private let origMaintenanceSecrets = DataMaintenance.secretStore
    private let origFactory = MCPService.shared.connectionFactory
    private let origEnabled = MCPService.shared.enabledStore
    private let origOAuth = MCPService.shared.oauth
    private let origDefaultModel = ModelManager.ModelIdentifier.defaultModelForConversation
    private let origAutoCreate = ConversationSelectionView.autoCreatesInitialConversationWhenEmpty

    private init(
        _ sandbox: DataAreaSandbox,
        keychain custom: (any KeychainBackend)?,
        puller: (any LegacyCloudKitPulling)?,
        oldDatabase seed: ((SQLiteTestSeeder) throws -> Void)?,
    ) throws {
        self.sandbox = sandbox
        self.puller = puller
        let fake = FakeKeychainBackend()
        keychain = fake
        secretStore = SecretStore(backend: custom ?? fake)
        account = OSAllocatedUnfairLock(initialState: Account(container: sandbox.container, token: DataAreaSandbox.tokenA))
        containerB = sandbox.folder.appendingPathComponent("containerB", isDirectory: true)
        try FileManager.default.createDirectory(at: containerB, withIntermediateDirectories: true)

        let databaseDir = sandbox.folder.appendingPathComponent("Objects.db", isDirectory: true)
        if let seed {
            let seeder = try SQLiteTestSeeder(databaseDir: databaseDir)
            try seed(seeder)
            try seeder.checkpointAndClose()
        }
        let reader = LegacySQLiteReader(databaseDir: databaseDir, readsDamaged: true)
        legacyReader = reader
        (enabledDefaults, enabledSuite) = try StorageUnitTestSupport.makeDefaults("Enabled")

        ChatSelection.shared.select(.none)
        ConversationSelectionView.autoCreatesInitialConversationWhenEmpty = false
        previousEnvironment = AppEnvironment.swapForTesting(.init(legacyDatabase: reader))

        let account = account
        let directories = sandbox.directories
        FDConvDataArea.resetForTesting()
        FDConvDataArea.directoriesProvider = { directories }
        FDConvDataArea.versionProviderFactory = { FakeVersionProvider() }
        FDConvDataArea.environmentProvider = { syncEnabled in
            let now = account.withLock { $0 }
            return DataAreaEnvironment(ubiquityContainer: now.container, ubiquityIdentityToken: now.token, syncEnabled: syncEnabled, isDebug: false)
        }
        FDConvSession.packageRootSource = .init(
            resolve: { try FDConvDataArea.conversationsRoot() },
            state: { FDConvDataArea.rootState() },
        )
        ConversationManager.prepareDataAreaAtLaunch = { _ = try FDConvDataArea.prepare() }
        ConversationManager.shouldShowGuideMessage = false
        DataAreaSyncStatusMonitor.shared.accountStatusProbe = { .noAccount }

        ModelManager.shared.secretStore = secretStore
        MCPService.shared.secretStore = secretStore
        MCPService.shared.connectionFactory = { _ in MCPTestSpy() }
        MCPService.shared.enabledStore = MCPServerDeviceEnabledStore(defaults: enabledDefaults, key: "")
        MCPService.shared.oauth = MCPOAuthManager(store: signIns, presenter: MCPOAuthWebPresenter())

        let models = sandbox.folder.appendingPathComponent("LocalModels", isDirectory: true)
        let sharedModels = sandbox.folder.appendingPathComponent("SharedModels", isDirectory: true)
        for folder in [models, sharedModels] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        DataMaintenance.secretStore = secretStore
        DataMaintenance.localModelDirProvider = { models }
        let modelDownloads = sandbox.folder.appendingPathComponent("LocalModelsTemp", isDirectory: true)
        DataMaintenance.localModelDownloadTempDirProvider = { modelDownloads }
        DataMaintenance.appGroupCloudModelsURL = { sharedModels }
        DataMaintenance.evaluationDeleteHandler = { _ in }
        let documents = sandbox.folder
        DataMaintenance.setAsideDatabasesFolder = { documents }

        SyncSettings.setSyncEnabled(true)
        UserDefaults.standard.removeObject(forKey: LegacyDataCleanup.signedOutDefaultsKey)
        configureCoordinator()
    }

    /// Runs `body` on a device signed in to account A with sync on. Everything is put back, also after an error.
    static func with(
        _ label: String,
        keychain: (any KeychainBackend)? = nil,
        puller: (any LegacyCloudKitPulling)? = nil,
        oldDatabase: ((SQLiteTestSeeder) throws -> Void)? = nil,
        _ body: (SyncedDevice) async throws -> Void,
    ) async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        let sandbox = try DataAreaSandbox(label)
        defer { sandbox.finish() }
        let device = try SyncedDevice(sandbox, keychain: keychain, puller: puller, oldDatabase: oldDatabase)
        // The app starts with an empty list; the test host's may hold a conversation its sidebar made a moment ago.
        await ConversationManager.shared.files.resetAndStopReconciler()
        OldDataDeletionRun.shared.forgetResult()
        do {
            try await body(device)
        } catch {
            await device.restore()
            throw error
        }
        await device.restore()
    }

    private func configureCoordinator() {
        let puller = puller
        let coordinator = DataAreaMigrationCoordinator.shared
        coordinator.configurationProvider = {
            var configuration = DataAreaMigrationOrchestrator.Configuration()
            configuration.skipLegacyCloudPull = puller == nil
            return configuration
        }
        coordinator.cloudPullerFactory = { puller ?? NoHistory() }
        coordinator.isCloudSyncSupported = { puller != nil }
    }

    private func restore() async {
        await DataEraser.shared.resetForTesting()
        await DataAreaMigrationCoordinator.shared.resetForTesting()
        ChatSelection.shared.select(.none)
        ConversationSessionManager.shared.closeAndInvalidateAllSessions()
        await ConversationManager.shared.files.resetAndStopReconciler()
        await SmallFilesCoordinator.shared.deactivate()
        await DataAreaQueue.drainAllQueues()
        FDConvDataArea.resetForTesting()
        DataAreaSyncStatusMonitor.shared.resetForTesting()
        DataAreaStorageQuotaTracker.shared.reset()
        DataMaintenance.resetHooksForTesting()
        DataMaintenance.secretStore = origMaintenanceSecrets

        legacyReader.close()
        // An erase leaves another one.
        AppEnvironment.current.legacyDatabase.close()
        AppEnvironment.restoreForTesting(previousEnvironment)
        UserDefaults.standard.removeObject(forKey: LegacyDataCleanup.signedOutDefaultsKey)
        SyncSettings.setSyncEnabled(origSync)
        ConversationManager.shouldShowGuideMessage = origGuide
        FDConvSession.packageRootSource = origRootSource
        ConversationManager.prepareDataAreaAtLaunch = origPrepare
        ModelManager.shared.secretStore = origModelSecrets
        MCPService.shared.secretStore = origMCPSecrets
        MCPService.shared.connectionFactory = origFactory
        MCPService.shared.enabledStore = origEnabled
        MCPService.shared.oauth = origOAuth
        ModelManager.ModelIdentifier.defaultModelForConversation = origDefaultModel
        ConversationSelectionView.autoCreatesInitialConversationWhenEmpty = origAutoCreate
        enabledDefaults.removePersistentDomain(forName: enabledSuite)

        ConversationManager.shared.scanAll()
        ModelManager.shared.cloudModels.send(ModelManager.shared.scanCloudModels())
        MCPService.shared.updateFromDatabase()
        ChatTemplateManager.shared.reloadFromStorage()
    }

    // MARK: What Happens On The Device

    /// Opens the data area without the launch steps (no 5.x data is moved).
    @discardableResult
    func open() async throws -> any DataArea {
        let area = try await DataAreaQueue.shared.perform { try FDConvDataArea.reopen(post: false) }.area
        sandbox.track(area)
        await ConversationManager.switchDataArea(to: area)
        await SmallFilesCoordinator.shared.activate(area: area, secretStore: secretStore)
        return area
    }

    /// Starts the app and waits until everything it moves is moved.
    func launch() async throws -> any DataArea {
        DataAreaMigrationCoordinator.shared.startAtLaunch()
        return try await settledArea()
    }

    /// The app is closed and started again: the calls of `main.swift`, the selected chat opened by the first screen, then
    /// `AppDelegate`. `beforeOpening` runs while the data area is not open yet. Returns the selected chat. `waitsForContinue`: as
    /// outside of tests, where a first upgrade waits for "Continue"; when it does, this returns.
    @discardableResult
    func startAgain(waitsForContinue: Bool = false, beforeOpening: () -> Void = {}) async -> Conversation.ID? {
        ChatSelection.shared.select(.none)
        ConversationSessionManager.shared.closeAndInvalidateAllSessions()
        await DataAreaMigrationCoordinator.shared.resetForTesting()
        await ConversationManager.shared.files.resetAndStopReconciler()
        await SmallFilesCoordinator.shared.deactivate()
        await DataAreaQueue.drainAllQueues()
        FDConvDataArea.clearActiveArea()
        legacyReader.close()
        // Another start is another process: what the one before still does with its reader does not count for this one.
        if AppEnvironment.current.legacyDatabase as? LegacySQLiteReader === legacyReader {
            legacyReader = LegacySQLiteReader(databaseDir: legacyReader.databaseDir, readsDamaged: true)
            AppEnvironment.swapForTesting(.init(legacyDatabase: legacyReader))
        }
        openCountAtStart = legacyReader.openCount
        configureCoordinator()

        ModelManager.shared.cloudModels.send(ModelManager.shared.scanCloudModels())
        ConversationManager.shared.scanAll()
        MCPService.shared.updateFromDatabase()
        MCPService.shared.purgeOrphanedAuthorization()
        MCPService.shared.purgeOrphanedEnabledStates()
        let selection = ChatSelection()
        let openSelected = {
            if let id = selection.latestSelection.identifier { _ = ConversationSessionManager.shared.session(for: id) }
        }
        if !waitsForContinue { openSelected() }
        beforeOpening()
        AppDelegate.startMigration(isRunningTests: !waitsForContinue)
        // Here as in the app: its first screen is made after `AppDelegate` was asked.
        if waitsForContinue { openSelected() }
        if waitsForContinue, await isWaitingForContinue() {
            if let area = FDConvDataArea.activeArea { sandbox.track(area) }
            return selection.latestSelection.identifier
        }
        await settle()
        if let area = FDConvDataArea.activeArea { sandbox.track(area) }
        let selected = selection.latestSelection.identifier
        // A reset that was closed holds it.
        if let selected, !DataAreaMigrationCoordinator.shared.holdsOldData {
            await ConversationSessionManager.shared.session(for: selected).waitUntilOpen()
            await settle()
        }
        return selected
    }

    /// How often the 5.x database was opened since the app was started (`startAgain`).
    var oldDatabaseOpenCount: Int { legacyReader.openCount - openCountAtStart }
    private var openCountAtStart = 0

    /// The iCloud account is another one now (or none), as `.NSUbiquityIdentityDidChange` reports it.
    func changeAccount(container: URL?, token: Data?) async throws -> any DataArea {
        account.withLock { $0 = Account(container: container, token: token) }
        await DataAreaSwitchCoordinator.shared.handleAccountIdentityChange()
        guard await !isWaitingForContinue() else {
            let area = try #require(FDConvDataArea.activeArea)
            sandbox.track(area)
            return area
        }
        return try await settledArea()
    }

    /// Whether the launch waits for "Continue", once it knows.
    private func isWaitingForContinue() async -> Bool {
        let coordinator = DataAreaMigrationCoordinator.shared
        try? await ConvTest.waitUntil(timeout: .seconds(20)) {
            !coordinator.holdsOldData || coordinator.isAwaitingFirstUpgradeConfirmation || ICloudResetRun.holdsWhatIsHere
        }
        return coordinator.isAwaitingFirstUpgradeConfirmation
    }

    func setSync(_ enabled: Bool) async throws -> any DataArea {
        _ = try await DataAreaSwitchCoordinator.shared.setSyncEnabled(enabled)
        return try await settledArea()
    }

    /// "Delete Old Data": the 5.x database is gone.
    func removeOldDatabase() {
        legacyReader.close()
        let empty = LegacySQLiteReader(databaseDir: sandbox.folder.appendingPathComponent("NoObjects.db", isDirectory: true))
        legacyReader = empty
        AppEnvironment.swapForTesting(.init(legacyDatabase: empty))
    }

    /// "Erase All Data" of a version before 711: the 5.x database stays as it was.
    func eraseKeepingOldDatabase() async throws {
        AppEnvironment.current.legacyDatabase.close()
        let database = AppEnvironment.current.legacyDatabase.databaseDir, manager = FileManager.default
        let copy = sandbox.folder.appendingPathComponent("KeptObjects.db", isDirectory: true)
        try manager.copyItem(at: database, to: copy)
        try await DataMaintenance.eraseAllData()
        await settle()
        if manager.fileExists(atPath: database.path) { try manager.removeItem(at: database) }
        try manager.moveItem(at: copy, to: database)
        legacyReader = LegacySQLiteReader(databaseDir: database, readsDamaged: true)
        openCountAtStart = 0
        AppEnvironment.swapForTesting(.init(legacyDatabase: legacyReader))
    }

    /// "Reset": what the app does, then a start with fresh preferences (sync is off).
    func resetAndStartAgain() async throws -> any DataArea {
        let (made, suite) = try StorageUnitTestSupport.makeDefaults("Reset")
        nonisolated(unsafe) let defaults = made
        defer { defaults.removePersistentDomain(forName: suite) }
        let library = sandbox.directories.applicationSupport
        let temporary = sandbox.folder.appendingPathComponent("tmp", isDirectory: true)
        let database = sandbox.folder.appendingPathComponent("NoObjects.db", isDirectory: true)
        let didEnd = OSAllocatedUnfairLock(initialState: false)
        DataMaintenance.resetTargetsProvider = {
            DataMaintenance.ResetTargets(
                documents: [], library: [library], temporary: temporary, databaseDir: database,
                defaults: defaults, domain: suite, cleanCaches: {}, legacyDatabaseReset: {},
            )
        }
        DataMaintenance.terminationHandler = { didEnd.withLock { $0 = true } }
        await DataMaintenance.reset()
        try #require(didEnd.withLock { $0 })
        try #require(!FileManager.default.fileExists(atPath: sandbox.directories.local.appendingPathComponent(MigrationStateStore.fileName).path))

        SyncSettings.setSyncEnabled(false)
        await DataAreaMigrationCoordinator.shared.resetForTesting()
        configureCoordinator()
        return try await launch()
    }

    private func settledArea() async throws -> any DataArea {
        await settle()
        let area = try #require(FDConvDataArea.activeArea)
        sandbox.track(area)
        return area
    }

    func settle() async {
        // An erase goes on once the data area is open, and the migration after it.
        for _ in 1 ... 2 {
            await DataEraser.shared.waitUntilOverForTesting()
            await DataAreaMigrationCoordinator.shared.waitForBackgroundMigration()
        }
        await DataAreaQueue.drainAllQueues()
        await ConversationManager.shared.files.activeReconciler?.waitUntilIdle()
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
    }

    // MARK: What Is There

    var titlesInApp: [String] { ConversationManager.shared.conversations.value.values.map(\.title).sorted() }

    func conversationIds(in area: any DataArea) -> [String] {
        FDConvStore.packages(root: area.conversationsURL).compactMap(FDConvStore.conversationId(ofPackage:)).sorted()
    }

    func modelFiles(in area: any DataArea) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: area.modelsURL.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
    }

    /// The key as the other devices get it: only what is in the iCloud Keychain counts.
    func modelKeyInICloudKeychain(_ id: String) -> String? {
        guard keychain.storedItem(service: SecretStore.modelSecretService, account: id, synchronizable: true) != nil else { return nil }
        return secretStore.readModelSecret(for: id)?.token
    }

    func headerInICloudKeychain(_ id: String) -> String? {
        guard keychain.storedItem(service: SecretStore.mcpHeaderService, account: id, synchronizable: true) != nil else { return nil }
        return secretStore.readMCPHeader(for: id)
    }

    /// Ids of all models and tool servers with something in the Keychain.
    var idsInKeychain: [String] {
        [SecretStore.modelSecretService, SecretStore.mcpHeaderService]
            .flatMap { keychain.allEntries(forService: $0).keys.map(\.account) }.sorted()
    }

    /// The same, only what is in the iCloud Keychain.
    var idsInICloudKeychain: [String] {
        [SecretStore.modelSecretService, SecretStore.mcpHeaderService]
            .flatMap { keychain.allEntries(forService: $0).keys.filter(\.synchronizable).map(\.account) }.sorted()
    }

    /// The iCloud Keychain belongs to the account: another account does not have these items.
    func iCloudKeychainOfAnotherAccount() {
        for service in [SecretStore.modelSecretService, SecretStore.mcpHeaderService] {
            _ = keychain.deleteAll(service: service, synchronizable: true)
        }
    }
}

/// The 5.x data of these tests: two chats, a model with a key and a tool server with a header.
enum OldAppData {
    static let date = Date(timeIntervalSince1970: 1_765_800_000)
    static let chatIds = ["aaaa1111-1111-4111-8111-111111111111", "bbbb2222-2222-4222-8222-222222222222"]
    static let chatTitles = ["Old 5.x Chat 1", "Old 5.x Chat 2"]
    static let modelId = "cccc3333-3333-4333-8333-333333333333"
    static let serverId = "dddd4444-4444-4444-8444-444444444444"
    static let header = #"{"Authorization":"Bearer old-header"}"#

    static func model() -> CloudModel {
        let model = CloudModel(
            deviceId: "old-device", objectId: modelId, model_identifier: "old/model", creation: date,
            endpoint: "https://api.example.invalid/v1/chat/completions", token: "old-key", name: "Old 5.x Model",
        )
        model.markModified(date)
        return model
    }

    static func server() -> ModelContextServer {
        let server = ModelContextServer(name: "Old 5.x Server", endpoint: "https://mcp.example.invalid/mcp", header: header)
        server.update(\.objectId, to: serverId)
        server.update(\.creation, to: date)
        server.markModified(date)
        return server
    }

    static func seed(_ seeder: SQLiteTestSeeder) throws {
        for (index, id) in chatIds.enumerated() {
            _ = try seeder.conversationMake {
                $0.update(\.objectId, to: id)
                $0.update(\.title, to: chatTitles[index])
                // Named already: otherwise the app names it after its first message when it is opened.
                $0.update(\.shouldAutoRename, to: false)
                $0.update(\.creation, to: date.addingTimeInterval(Double(index) * 100))
            }
            _ = try seeder.makeMessage(with: id) {
                $0.update(\.role, to: .user)
                $0.update(\.document, to: "Private message \(index + 1)")
                $0.update(\.creation, to: date.addingTimeInterval(Double(index) * 100 + 1))
            }
        }
        try seedKeysOnly(seeder)
    }

    static func seedKeysOnly(_ seeder: SQLiteTestSeeder) throws {
        try seeder.insert(model())
        try seeder.insert(server())
    }
}
