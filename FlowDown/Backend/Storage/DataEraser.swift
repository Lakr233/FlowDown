import Combine
import Foundation
import Logger
import os
import Storage

/// "Erase All Data". While the data area is closed, everything goes that does not tell what is new from what is old: models,
/// servers, templates, keys, what this device keeps for itself. Then the data area is in use again, and the conversations that
/// were there (`EraseRecord`) go one after the other. The app does not show them any more, and what is made or written from
/// then on stays. When the app is closed before the end, the next launch goes on.
final class DataEraser: @unchecked Sendable {
    static let shared = DataEraser()

    struct Progress: Equatable, Sendable {
        enum Step: Equatable, Sendable {
            /// Everything but the conversations. Nothing else can be done meanwhile.
            case models
            case conversations
            case finished
            /// `left` conversations are still there. Nil: what goes before them, too. 0: only what goes after them.
            case failed(left: Int?)
        }

        var step = Step.models
        /// How many of the conversations are gone.
        var erased = 0
        var total = 0
        /// They also go from iCloud and the other devices.
        var isSynced = false

        var isRunning: Bool { step == .models || step == .conversations }
    }

    /// Nil until something is erased. On the main thread.
    let progress = CurrentValueSubject<Progress?, Never>(nil)

    private struct State {
        var progress: Progress?
        var isPublishing = false
        /// What an erase that failed did not erase, for `retry`.
        var left: EraseRecord?
        var goingOn: Task<Void, Never>?
        var isOldDataInICloud = false
        /// Nothing else is left, and trying again finds the same (`OldDatabaseKept`).
        var isOldDatabaseKept = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// One erase of a data area. Used by one task or queue at a time.
    private final class Run: @unchecked Sendable {
        let area: any DataArea
        let token: Data?
        var record: EraseRecord
        /// The old database and the previous iCloud count as erased from the start. While no conversation is gone, this makes
        /// those that are only there come back.
        var takeBack: (() -> Void)?
        var isConversationErased = false

        init(area: any DataArea, token: Data?, record: EraseRecord) {
            self.area = area
            self.token = token
            self.record = record
        }
    }

    /// The iCloud account is another one now, or none, and what is erased belongs to the one before.
    private struct AccountChanged: Error {}

    private init() {}

    var isRunning: Bool { latest?.isRunning == true }

    /// `progress` before it reaches the main thread.
    var latest: Progress? { state.withLock { $0.progress } }

    /// Whether "Delete Old Data" is still there after the last erase, for what 5.x kept in iCloud.
    var isOldDataInICloud: Bool { state.withLock { $0.isOldDataInICloud } }

    // MARK: Erase, Try Again, Go On

    /// Everything that is there now. False while something is erased: nothing else is begun then.
    @discardableResult
    func start() -> Bool {
        let start = Self.start()
        guard begin(start) else { return false }
        Task.detached(priority: .userInitiated) {
            do { try await DataMaintenance.eraseAllData() } catch { Logger.app.errorFile("[Erase] not everything was erased: \(error.logCode)") }
        }
        return true
    }

    /// Returns once it is gone.
    func eraseEverything() async throws {
        // Before anything else: what comes from now on stays.
        let incoming = Self.incoming(), oldDatabase = OldDatabaseFingerprint(databaseAt: AppEnvironment.current.legacyDatabase.databaseLocation)
        let lastOpening = await ConversationManager.lastOpening
        try await reporting(Self.start()) { [self] in
            try await DataAreaSwitchCoordinator.shared.runSerializedOperation { [self] in
                let run = try await eraseModelsAndConversationList(incoming: incoming, oldDatabase: oldDatabase, lastOpening: lastOpening)
                DataAreaSwitchCoordinator.shared.leaveAreaInUse()
                try await eraseConversations(run)
            }
        }
    }

    /// What the last erase could not erase, and nothing that is new since. Everything when it failed before it had a list, which
    /// is before anything was erased.
    func retry() async throws {
        let (isFailed, left) = state.withLock { s -> (Bool, EraseRecord?) in
            if case .failed? = s.progress?.step { (true, s.left) } else { (false, nil) }
        }
        guard isFailed, begin(Self.start(left)) else { return }
        if let left { try await goOn(with: left) } else { try await DataMaintenance.eraseAllData() }
    }

    /// The person has seen that everything is gone.
    func forgetFinished() {
        state.withLock { if $0.progress?.step == .finished { $0.progress = nil } }
        publish()
    }

    /// The person closes the page. The old database has to stay when 5.x wrote to it since the tap, and everything else is gone:
    /// that is all this erase can do, as after the next launch. "Delete Old Data" and the next erase go on from there.
    func forgetKeptOldDatabase() {
        state.withLock { s in
            guard s.isOldDatabaseKept, s.progress?.step == .failed(left: 0) else { return }
            (s.progress, s.left, s.isOldDatabaseKept) = (nil, nil, false)
        }
        publish()
    }

    /// `area` is about to be opened. Whether there is something to go on with (`goOnAfterOpening`).
    func willOpen(_ area: any DataArea, token: Data?) -> Bool {
        var record: EraseRecord?, isLeftOnThisDevice = false
        do {
            record = area.access.isReadOnly ? nil : try EraseRecordStore.record(for: area, token: Self.token(token, of: area))
            isLeftOnThisDevice = try area.kind == .iCloud && EraseRecordStore.hasRecordOfThisDevice(beside: area)
            if isLeftOnThisDevice { try DataAreaSwitchCoordinator.shared.withDataOfThisDevice(noteOldDataErased) }
        } catch {
            // Nothing is erased now. The next launch may be able to read it.
            Logger.app.errorFile("[Erase] cannot read what is left to erase: \(error.logCode)")
        }
        ConversationsBeingErased.set(record, root: area.conversationsURL)
        state.withLock { s in
            guard let left = s.left, !left.isOf(area.identity, token: Self.token(token, of: area)) else { return }
            // It is in another data area, and cannot be tried again here.
            s.left = nil
            s.progress = nil
        }
        publish()
        return record != nil || isLeftOnThisDevice
    }

    /// The app was closed, or the account changed, before everything was erased.
    func goOnAfterOpening() {
        let task = Task.detached(priority: .userInitiated) { [self] in
            do { try await goOn(with: nil) } catch { Logger.app.errorFile("[Erase] cannot erase the rest: \(error.logCode)") }
        }
        state.withLock { $0.goingOn = task }
    }

    /// With the data area in use, in which there can be something new. `left`: nil for what is stored.
    private func goOn(with left: EraseRecord?) async throws {
        try await DataAreaSwitchCoordinator.shared.runSerializedOperation(keepsArea: true) { [self] in
            guard let area = DataMaintenance.resolveActiveDataArea(), isCurrent(area) else { return forget(left) }
            if left == nil, area.kind == .iCloud {
                do { try await DataAreaSwitchCoordinator.shared.eraseLeftOnThisDevice() } catch {
                    Logger.app.errorFile("[Erase] cannot erase what is left on this device: \(error.logCode)")
                }
            }
            let token = Self.token(FDConvDataArea.activeResult?.state.ubiquityIdentityToken, of: area)
            guard let record = try left ?? EraseRecordStore.record(for: area, token: token), record.isOf(area.identity, token: token) else {
                return forget(left)
            }
            try await reporting(Self.start(record)) { [self] in
                let run = Run(area: area, token: token, record: record)
                DataAreaSwitchCoordinator.shared.leaveAreaInUse()
                let isAskedAgain = left != nil || record.isOnlyAskedFor == true
                // The launch, when it was stopped before it came to this.
                let needsAttaching = { isAskedAgain && ConversationManager.shared.files.activeReconciler?.area !== area }
                do {
                    if isAskedAgain { try await startAgain(run) }
                    await hide(run)
                    if record.rest != nil { try await DataAreaQueue.shared.perform { [self] in try eraseListedModelsOnQueue(run) } }
                    if needsAttaching() {
                        await attach(area, listed: [])
                        DataAreaSwitchCoordinator.shared.continueMoveAfterLaunch()
                    }
                    if let names = run.record.toForget {
                        await reloadModels(erased: names)
                        try await noteForgotten(run)
                    }
                } catch let error as AccountChanged {
                    // It goes on when the account is back.
                    forget(run.record)
                    throw error
                } catch {
                    await end(run, left: run.record.conversations, wentOn: [], isClosed: needsAttaching())
                    throw error
                }
                try await eraseConversations(run)
            }
        }
    }

    // MARK: Models and the Rest

    private func eraseModelsAndConversationList(
        incoming: EraseRecord.Incoming, oldDatabase asked: OldDatabaseFingerprint?, lastOpening: Int,
    ) async throws -> Run {
        let coordinator = DataAreaMigrationCoordinator.shared
        let area: any DataArea = if let active = DataMaintenance.resolveActiveDataArea() {
            active
        } else {
            try await DataAreaQueue.shared.perform { try FDConvDataArea.prepare().area }
        }
        update { $0.isSynced = area.kind == .iCloud }
        let token = Self.token(FDConvDataArea.activeResult?.state.ubiquityIdentityToken, of: area)
        let files = ConversationManager.shared.files
        let ids = await MainActor.run { Array(ConversationManager.shared.conversations.value.keys) }
        let oldDatabase = coordinator.oldDatabaseToErase(for: area)
        var known: [(id: String, package: String?)] = ids.map { ($0, files.packagePath(for: $0)) }
        known += oldDatabase.conversationList().map { ($0.id, nil) }
        var oldSmallFiles = oldDatabase.cloudModelList().map { SmallFileKind.model.fileName(for: $0.objectId) }
        oldSmallFiles += oldDatabase.modelContextServerList().map { SmallFileKind.mcp.fileName(for: $0.objectId) }
        oldSmallFiles += oldDatabase.templateList().map { SmallFileKind.template.fileName(for: $0.objectId) }
        let historyToken = FDConvDataArea.accountToken
        let makeRecord: @Sendable () -> EraseRecord = { [known, oldSmallFiles] in
            var record = EraseRecord.everything(
                in: area, token: token, erasedAt: ConversationTimestamp.milliseconds(of: Date()), listed: known,
                alsoSmallFiles: oldSmallFiles, localModels: Self.namesOfLocalModels(),
            )
            record.setAsideDatabases = SetAsideDatabase.all(in: DataMaintenance.setAsideDatabasesFolder()).map(\.directory.lastPathComponent)
            if DataAreaMigrationCoordinator.shared.isOldDatabaseErasedToo(for: area) { record.oldDatabase = asked }
            record.historyToken = historyToken
            record.incoming = incoming
            return record
        }
        var asked = try await DataAreaQueue.shared.perform(makeRecord)
        do {
            // Before anything goes: nothing can be erased there.
            try checkAccess(of: area)
        } catch {
            state.withLock { [asked] in $0.left = asked }
            throw error
        }
        // What follows can take a while. When the app is closed in it, the next launch erases what was there at the tap.
        asked.isOnlyAskedFor = true
        await keep(&asked, for: area)
        await coordinator.stopAndWait()
        let historyUser = await coordinator.oldICloudUser()
        if historyUser != nil {
            asked.historyUser = historyUser
            await keep(&asked, for: area)
        }
        await FilesRequestRunner.shared.wipe(only: incoming.changes)
        defer { FilesCopyKeeper.shared.resume() }
        _ = await ConversationManager.shared.endAllRepliesBeforeErase()
        await MainActor.run {
            ChatSelection.shared.select(.none)
            // The drafts go with their conversations.
            ConversationSessionManager.shared.closeAndInvalidateAllSessions(keepingDrafts: true)
            ConversationManager.endOpenings(upTo: lastOpening)
        }
        await files.resetAndStopReconciler()
        await SmallFilesCoordinator.shared.deactivate()
        await DataAreaQueue.drainAllQueues()

        let run = try await Run(area: area, token: token, record: DataAreaQueue.shared.perform(makeRecord))
        run.record.historyUser = historyUser
        do {
            try checkAccess(of: area)
            try await DataAreaQueue.shared.perform { [self] in
                let waiting = try DataAreaSwitchCoordinator.shared.waitingItemsOnQueue(for: area)
                run.record.add(waiting.conversations, smallFiles: waiting.smallFiles)
                let total = run.record.conversations.count
                update { $0.total = total }
                try eraseModelsOnQueue(run)
            }
        } catch let error as AccountChanged where run.takeBack != nil {
            // The list is stored: it goes on when the account is back.
            ConversationsBeingErased.set(run.record, root: area.conversationsURL)
            await attach(area, listed: ids)
            forget(run.record)
            throw error
        } catch {
            await end(run, left: run.record.conversations, wentOn: [], isClosed: true, listed: ids)
            throw error
        }
        let erased = Set(run.record.conversations.map(\.listId))
        await MainActor.run { ConversationManager.shared.forgetUnsent { !erased.contains($0.lowercased()) } }
        ConversationsBeingErased.set(run.record, root: area.conversationsURL)
        await attach(area, listed: ids)
        await DataMaintenance.forgetModelsAndServers(
            models: { _ in true }, servers: { _ in true }, accounts: Self.ids(.managedModel, in: run.record.toForget ?? []),
        )
        do { try await noteForgotten(run) } catch {
            Logger.app.errorFile("[Erase] cannot store that the servers are forgotten: \(error.logCode)")
        }
        #if !targetEnvironment(macCatalyst)
            SharedFilesDomain.signalChanges()
        #endif
        _ = await DataAreaSyncStatusMonitor.shared.refreshNow()
        return run
    }

    /// With what waits on this device to go into the iCloud of `area`.
    private func keep(_ asked: inout EraseRecord, for area: any DataArea) async {
        do {
            asked = try await DataAreaQueue.shared.perform { [asked] in
                var asked = asked
                let waiting = try DataAreaSwitchCoordinator.shared.waitingItemsOnQueue(for: area)
                asked.add(waiting.conversations, smallFiles: waiting.smallFiles)
                try EraseRecordStore.save(asked, for: area)
                return asked
            }
        } catch {
            Logger.app.errorFile("[Erase] cannot store yet what is to be erased: \(error.logCode)")
        }
    }

    /// Everything but the conversations, with nothing in use. Whatever does not tell how old it is may be erased here only.
    private func eraseModelsOnQueue(_ run: Run) throws {
        try checkAccount(run)
        try beginOnQueue(run)
        eraseWithoutListOnQueue()
        try Self.eraseIncoming(of: run.record)
        if run.area.kind == .iCloud {
            // The next launch would put it into iCloud.
            try DataAreaSwitchCoordinator.shared.eraseWaitingMoveOnQueue(for: run.area) { run.isConversationErased = true }
        }
        try eraseSmallFilesOnQueue(run, names: run.record.rest?.smallFiles ?? [])
        // The keys in the iCloud Keychain are those of the account signed in now.
        try checkAccount(run)
        if run.area.kind == .iCloud {
            // Both services, across the iCloud Keychain and the fallback on this device. Sign-ins of servers go by themselves.
            try DataMaintenance.secretStore.clearAllFlowDownSecrets()
        } else {
            // The keys in the iCloud Keychain are the other devices', too.
            try DataMaintenance.secretStore.clearLocalFallbackSecrets()
        }
        SubscriptionAccountStore.eraseCredentials()
        DataMaintenance.removeContents(of: DataMaintenance.localModelDirProvider())
        eraseLocalStateOnQueue(run)
        try modelsAreErasedOnQueue(run)
        DataAreaMigrationCoordinator.shared.markMigrationCompletedAfterEraseOnQueue(for: run.area)
    }

    /// The same when something can be new since: only what is in the list, and was not written again.
    private func eraseListedModelsOnQueue(_ run: Run) throws {
        guard let rest = run.record.rest else { return }
        let erasedAt = run.record.erasedAt
        let newer = try DataAreaSwitchCoordinator.shared.eraseWaitingMoveOnQueue(for: run.area, listedIn: run.record) { run.isConversationErased = true }
        let names = rest.smallFiles.filter { name in
            guard !newer.contains(name.lowercased()), let file = SmallFileKind.parseMarkerName(name) else { return false }
            return !EraseRecord.wasChanged(file.kind, at: file.kind.fileURL(in: run.area, id: file.id), after: erasedAt)
        }
        eraseWithoutListOnQueue(
            notNewerThan: erasedAt,
            models: Self.ids(.model, in: names),
            accounts: Self.ids(.managedModel, in: names),
        )
        try Self.eraseIncoming(of: run.record)
        try eraseSmallFilesOnQueue(run, names: names)
        try checkAccount(run)
        let store = DataMaintenance.secretStore, isSynced = run.area.kind == .iCloud
        for case let (kind, id)? in names.map(SmallFileKind.parseMarkerName) {
            switch kind {
            case .model: try isSynced ? store.deleteModelSecret(for: id) : store.deleteLocalFallbackModelSecret(for: id)
            case .mcp: try isSynced ? store.deleteMCPHeader(for: id) : store.deleteLocalFallbackMCPHeader(for: id)
            case .template, .managedModel: break
            }
        }
        // Someone may have signed in since the tap. Then only the sign-ins of the erased accounts go (`reloadModels`).
        if !Self.hasSubscriptionAccounts(in: [run.area, DataMaintenance.resolveActiveDataArea() ?? run.area]) {
            SubscriptionAccountStore.eraseCredentials()
        }
        let localModels = DataMaintenance.localModelDirProvider()
        for name in rest.localModels {
            let folder = localModels.appendingPathComponent(name)
            if !EraseRecord.isNewer(folder, than: erasedAt) { try? FileManager.default.removeItem(at: folder) }
        }
        eraseLocalStateOnQueue(run, notNewerThan: erasedAt)
        try modelsAreErasedOnQueue(run)
    }

    /// Before the first file goes: when the app is closed halfway, or the rest cannot be erased, what is gone would come back
    /// from the old database or the previous iCloud, and nothing would know what is left to erase.
    private func beginOnQueue(_ run: Run) throws {
        let takeBackEndOfPull = try DataAreaMigrationCoordinator.shared.endLegacyPullBeforeEraseOnQueue(for: run.area)
        run.takeBack = takeBackEndOfPull
        let takeBackErasedMark = try DataAreaMigrationCoordinator.shared.markOldDatabaseErasedOnQueue(
            for: run.area, token: run.record.historyToken, user: run.record.historyUser, asked: run.record.oldDatabase,
        )
        run.takeBack = {
            takeBackErasedMark()
            takeBackEndOfPull()
        }
        run.record.isOnlyAskedFor = nil
        try EraseRecordStore.save(run.record, for: run.area)
    }

    private func startAgain(_ run: Run) async throws {
        await DataAreaMigrationCoordinator.shared.stopAndWait()
        try checkAccess(of: run.area)
        try await DataAreaQueue.shared.perform { [self] in
            // A migration that went on since may have written what was only in the old data.
            run.record.findPackages(root: run.area.conversationsURL)
            try beginOnQueue(run)
            DataAreaMigrationCoordinator.shared.markMigrationCompletedAfterEraseOnQueue(for: run.area)
        }
    }

    /// `time`: nothing that was made or went on since. `models` and `accounts` are erased, by their lowercased ids: what
    /// other apps get to know of them is written again with every change of the list.
    private func eraseWithoutListOnQueue(notNewerThan time: Int64? = nil, models: Set<String> = [], accounts: Set<String> = []) {
        try? DataMaintenance.evaluationDeleteHandler(time)
        HubModelDownloader.removeUnfinishedDownloads(in: DataMaintenance.localModelDownloadTempDirProvider(), notNewerThan: time)
        if let time {
            DataMaintenance.removeContents(of: LargeTextAttachmentStaging.directory, notNewerThan: time)
        } else {
            LargeTextAttachmentStaging.removeAll()
        }
        if let appGroupModels = DataMaintenance.appGroupCloudModelsURL() {
            DataMaintenance.removeContents(of: appGroupModels, notNewerThan: time)
            for file in (try? FileManager.default.contentsOfDirectory(at: appGroupModels, includingPropertiesForKeys: nil)) ?? []
                where models.contains(file.deletingPathExtension().lastPathComponent.lowercased())
            {
                try? FileManager.default.removeItem(at: file)
            }
        }
        if let appGroupSubscriptions = DataMaintenance.appGroupSubscriptionAccountsURL() {
            DataMaintenance.removeContents(of: appGroupSubscriptions, notNewerThan: time)
            for file in (try? FileManager.default.contentsOfDirectory(at: appGroupSubscriptions, includingPropertiesForKeys: nil)) ?? []
                where accounts.contains(file.deletingPathExtension().lastPathComponent.lowercased())
            {
                try? FileManager.default.removeItem(at: file)
            }
        }
        if let appGroupLocks = DataMaintenance.appGroupSubscriptionLocksURL() {
            DataMaintenance.removeContents(of: appGroupLocks, notNewerThan: time)
        }
        if let appGroupKeyboard = DataMaintenance.appGroupKeyboardURL() {
            DataMaintenance.removeContents(of: appGroupKeyboard, notNewerThan: time)
        }
        KeyboardPreferences.reset(in: DataMaintenance.appGroupKeyboardDefaults())
        #if !targetEnvironment(macCatalyst)
            FileProviderDarwinNotify.post(name: AppGroup.keyboardSettingsDidChangeNotification)
        #endif
    }

    private func eraseSmallFilesOnQueue(_ run: Run, names: [String]) throws {
        let area = run.area
        let files = names.compactMap(SmallFileKind.parseMarkerName)
        // A marker deletes the item on every device as soon as sync is on: with sync off, it goes from this device only.
        for file in files where area.kind == .iCloud {
            try DataAreaFiles.writeSmallFile(Data(), to: file.kind.markerURL(in: area, id: file.id))
        }
        for file in files {
            let url = file.kind.fileURL(in: area, id: file.id)
            if DataAreaItems.status(of: url) == .downloaded { try DataAreaFiles.remove(url) }
        }
    }

    /// What this device keeps beside the data area, but nothing of a conversation in the list: that goes with it. `time`: only
    /// what was not written since, and nothing that the data area in use needs.
    private func eraseLocalStateOnQueue(_ run: Run, notNewerThan time: Int64? = nil) {
        let root = run.area.conversationsURL
        let manager = FileManager.default
        let folder = DataAreaRegistry.localFolder(for: run.area) ?? FDConvStore.localStateFolder(forRoot: root)
        let ids = Set(run.record.conversations.compactMap(\.id))
        for entry in (try? manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] {
            let name = entry.lastPathComponent
            if name == FDConvStore.replyDraftsFolderName {
                let drafts = (try? manager.contentsOfDirectory(at: entry, includingPropertiesForKeys: nil)) ?? []
                DataMaintenance.removeContents(of: entry, keeping: drafts.filter { draft in
                    draft.lastPathComponent.split(separator: ".").first.map { ids.contains($0.lowercased()) } ?? false
                }, notNewerThan: time)
            } else if name == LocalSecretFailures.fileName || [
                FDConvStore.pendingDeletionsFileName, PendingConversationEdits.fileName, LocalSecretFailures.fileName,
            ].contains(where: { name.hasPrefix("\($0).corrupt-") }), time.map({ !EraseRecord.isNewer(entry, than: $0) }) ?? true {
                try? manager.removeItem(at: entry)
            }
        }
        guard time == nil else { return }
        let edits = PendingConversationEdits.fileURL(root: root)
        do { try PendingConversationEdits.removeAll(exceptOf: run.record.conversations, in: edits) } catch {
            PendingConversationEdits.forgetUnstored(in: edits)
            Logger.app.errorFile("[Erase] cannot remove pending edits: \(error.logCode)")
        }
        // A conversation that stays is noted in it again when it is read.
        try? manager.removeItem(at: folder.appendingPathComponent(AttachmentCleanup.fileName))
        let deletions = FDConvStore.pendingDeletionsURL(root: root)
        if FDConvStore.pendingDeletions(in: deletions).isEmpty { try? manager.removeItem(at: deletions) }
        let index = ConversationIndex.defaultFileURL(for: run.area)
        for suffix in ["", "-wal", "-shm"] { try? manager.removeItem(at: URL(fileURLWithPath: index.path + suffix)) }
    }

    private func modelsAreErasedOnQueue(_ run: Run) throws {
        var record = run.record
        record.toForget = record.rest?.smallFiles
        record.rest = nil
        try EraseRecordStore.save(record, for: run.area)
        run.record = record
    }

    private func noteForgotten(_ run: Run) async throws {
        run.record.toForget = nil
        try await DataAreaQueue.shared.perform { try EraseRecordStore.save(run.record, for: run.area) }
    }

    /// Lowercased ids of the kind, from names of small files.
    private static func ids(_ kind: SmallFileKind, in names: [String]) -> Set<String> {
        Set(names.compactMap { kind.parseFileName($0)?.lowercased() })
    }

    private static func hasSubscriptionAccounts(in areas: [any DataArea]) -> Bool {
        areas.contains { area in
            DataAreaItems.list(in: area.managedModelsURL).contains { SmallFileKind.managedModel.parseFileName($0.name) != nil }
        }
    }

    private func reloadModels(erased names: [String]) async {
        await SmallFilesCoordinator.shared.reloadNow()
        let gone = names.filter { name in
            guard let area = SmallFilesCoordinator.shared.activeArea, let file = SmallFileKind.parseMarkerName(name) else { return true }
            return area.status(of: file.kind.fileURL(in: area, id: file.id)) == .missing
        }
        let models = Self.ids(.model, in: gone), servers = Self.ids(.mcp, in: gone)
        await DataMaintenance.forgetModelsAndServers(
            models: { models.contains($0) }, servers: { servers.contains($0) }, accounts: Self.ids(.managedModel, in: gone),
        )
        await MainActor.run { ModelManager.shared.localModels.send(ModelManager.shared.scanLocalModels()) }
    }

    // MARK: What the App Takes In by Itself

    private static func incoming() -> EraseRecord.Incoming {
        var files: [String: UInt64] = [:]
        #if !targetEnvironment(macCatalyst)
            for file in (try? FileManager.default.contentsOfDirectory(at: ConversationManager.inboxURL, includingPropertiesForKeys: nil)) ?? []
                where file.pathExtension.lowercased() == ConversationFileFormat.packageExtension || LocalModel.isPackageName(file.lastPathComponent)
            {
                files[file.lastPathComponent] = number(of: file)
            }
        #endif
        let changes = FDConvDataArea.fileProviderContainerURLProvider().map { FilesRequestStore(containerURL: $0).names() }
        return .init(files: files, changes: changes ?? [])
    }

    private static func number(of file: URL) -> UInt64? {
        (try? FileManager.default.attributesOfItem(atPath: file.path)[.systemFileNumber] as? NSNumber)?.uint64Value
    }

    /// At a launch several ask for it at the same time.
    private static let incomingLock = NSLock()

    private static func eraseIncoming(of record: EraseRecord) throws {
        guard let incoming = record.incoming else { return }
        try incomingLock.withLock {
            for (name, number) in incoming.files {
                let file = ConversationManager.inboxURL.appendingPathComponent(name)
                if self.number(of: file) == number { try FileManager.default.removeItem(at: file) }
            }
            guard !incoming.changes.isEmpty, let containerURL = FDConvDataArea.fileProviderContainerURLProvider() else { return }
            let store = FilesRequestStore(containerURL: containerURL)
            for name in Set(store.names()).intersection(incoming.changes) { try store.remove(named: name) }
        }
    }

    /// Before anything is taken in: the app may have been closed before an erase came to it, also one of another account, which
    /// waits. When this throws, nothing says what may be taken in.
    static func eraseIncomingOfClosedErase() throws {
        for record in try EraseRecordStore.all(in: FDConvDataArea.directoriesProvider().local) { try eraseIncoming(of: record) }
    }

    // MARK: Conversations

    private func eraseConversations(_ run: Run) async throws {
        let root = run.area.conversationsURL, erasedAt = run.record.erasedAt, isSynced = run.area.kind == .iCloud
        update { $0.step = .conversations }
        var left: [EraseRecord.Conversation] = [], wentOn: [EraseRecord.Conversation] = []
        var failure: (any Error)?
        for conversation in run.record.conversations {
            // Signed out meanwhile: it goes on when the account is back.
            guard isCurrent(run.area) else {
                forget(run.record)
                throw CancellationError()
            }
            do {
                let result = try await DataAreaQueue.conversation(conversation.listId).perform {
                    try ConversationDeletion.erase(conversation, erasedAt: erasedAt, root: root, writesMarker: isSynced)
                }
                switch result {
                case .erased: run.isConversationErased = true
                case .notHere: break
                case .wentOn:
                    wentOn.append(conversation)
                    update { $0.total -= 1 }
                    continue
                }
                update { $0.erased += 1 }
            } catch {
                Logger.app.errorFile("[Erase] cannot erase \(SyncLog.name(conversation.listId)): \(error.logCode)")
                left.append(conversation)
                failure = failure ?? error
            }
        }
        Self.removeEmptyFolders(of: run.record, in: root)
        if failure == nil { failure = await Self.eraseOldDatabases(of: run.record, in: run.area) }
        await end(
            run, left: left, wentOn: wentOn, isOldDatabaseLeft: left.isEmpty && failure != nil, isOldDatabaseKept: failure is OldDatabaseKept,
        )
        if let failure { throw failure }
    }

    private static func eraseOldDatabases(of record: EraseRecord, in area: any DataArea) async -> (any Error)? {
        do {
            return try await DataAreaQueue.shared.perform { eraseOldDatabasesOnQueue(of: record, in: area) }
        } catch { return error }
    }

    /// Those 5.x set aside, then its own: while anything of this erase is left, that one is still there.
    private static func eraseOldDatabasesOnQueue(of record: EraseRecord, in area: any DataArea) -> (any Error)? {
        if let error = DataMaintenance.deleteSetAsideDatabases(named: Set(record.setAsideDatabases ?? [])) { return error }
        guard let asked = record.oldDatabase else { return nil }
        do {
            try DataAreaMigrationCoordinator.shared.deleteErasedOldDatabaseOnQueue(asked, for: area, askedIn: record.areaIdentity)
            return nil
        } catch {
            Logger.app.errorFile("[Erase] the old database stays: \(error.logCode)")
            return error
        }
    }

    /// What is still there comes back into the list. `isClosed`: the data area is not in use. `isOldDatabaseLeft`: nothing but
    /// databases of 5.x is left, which are in no list. `isOldDatabaseKept`: because it has to be.
    private func end(
        _ run: Run, left: [EraseRecord.Conversation], wentOn: [EraseRecord.Conversation], isOldDatabaseLeft: Bool = false,
        isOldDatabaseKept: Bool = false, isClosed: Bool = false, listed: [Conversation.ID] = [],
    ) async {
        let area = run.area, root = area.conversationsURL
        let isFailed = !left.isEmpty || run.record.rest != nil
        var back = left + wentOn
        if isFailed, !run.isConversationErased, run.takeBack != nil {
            _ = try? await DataAreaQueue.shared.perform { run.takeBack?() }
            back = run.record.conversations
        }
        let backIds = Set(back.map(\.listId))
        let gone = Set(run.record.conversations.map(\.listId)).subtracting(backIds)
        await MainActor.run { ConversationManager.shared.forgetUnsent { gone.contains($0.lowercased()) } }
        await ConversationManager.shared.saveRichEditorObjectsNow()
        do {
            if isOldDatabaseLeft, !isOldDatabaseKept {
                // The next launch tries once more.
                var databases = run.record
                databases.conversations = []
                (databases.toForget, databases.incoming) = (nil, nil)
                try EraseRecordStore.save(databases, for: area)
            } else {
                try EraseRecordStore.remove(for: area, token: run.token)
            }
            if area.kind == .local, !isFailed, wentOn.isEmpty {
                // What is erased waits for no iCloud account any more.
                try await DataAreaQueue.shared.perform { try DataAreaSwitchCoordinator.shared.eraseWaitingMoveOnQueue(for: area) }
            }
        } catch {
            Logger.app.errorFile("[Erase] cannot store that it is over: \(error.logCode)")
        }
        ConversationsBeingErased.set(nil, root: root)
        let files = ConversationManager.shared.files
        // Without a deletion marker, one that is opened from a file later has the same id.
        if area.kind == .local { files.stopHiding(gone) }
        if isClosed {
            await attach(area, listed: listed)
        } else if !back.isEmpty {
            files.stopHiding(backIds)
            if let reconciler = files.activeReconciler, reconciler.area === area {
                await Task.detached(priority: .userInitiated) { reconciler.reconcileDisk() }.value
            }
        }
        // Goes on with what was stopped, as the next launch would.
        if isFailed, run.takeBack != nil { DataAreaMigrationCoordinator.shared.handleActiveAreaChanged(to: area) }
        if isFailed || !back.isEmpty { await DataMaintenance.reloadAfterErase(erasedConversations: []) }
        _ = await DataAreaSyncStatusMonitor.shared.refreshNow()

        var record = run.record
        record.conversations = left
        let isRestLeft = record.rest != nil, isOver = !isFailed && !isOldDatabaseLeft
        let isOldDataInICloud = await isOver ? Self.isOldDataInICloud(historyUser: record.historyUser) : false
        state.withLock { [record] in
            ($0.left, $0.isOldDataInICloud, $0.isOldDatabaseKept) = (isOver ? nil : record, isOldDataInICloud, isOldDatabaseKept)
        }
        update { $0.step = isOver ? .finished : .failed(left: isRestLeft ? nil : left.count) }
    }

    /// `historyUser`: who was signed in without iCloud Drive.
    private static func isOldDataInICloud(historyUser: String?) async -> Bool {
        let isSignedOut = await LegacyDataCleanup.lookWhetherSignedOut()
        guard !isSignedOut, FDConvDataArea.accountToken != nil || historyUser != nil else { return false }
        return await MainActor.run {
            LegacyDataCleanup.canDelete(
                DataAreaMigrationCoordinator.shared.uiSnapshot.value, persisted: .live,
                hasLegacyDatabase: AppEnvironment.current.legacyDatabase.hasLegacyDatabase,
            )
        }
    }

    // MARK: On This Device, With iCloud in Use

    /// iCloud was not there when everything was erased, the app was closed before the end, and now iCloud is there. As if the erase
    /// had ended before: the app does not show this data any more, and before anything of it goes into iCloud, the list is
    /// gone through. Returns what could not be erased, which stays in the list and on this device. On `DataAreaQueue`.
    func eraseLeftOnQueue(in local: any DataArea) throws -> Set<String> {
        try noteOldDataErased(in: local)
        guard let record = try EraseRecordStore.record(for: local, token: nil) else { return [] }
        guard !local.access.isReadOnly else { return record.itemPaths }
        let run = Run(area: local, token: nil, record: record)
        if record.rest != nil {
            do { try eraseListedModelsOnQueue(run) } catch {
                Logger.app.errorFile("[Erase] cannot erase the models left on this device: \(error.logCode)")
            }
        }
        let toForget = run.record.toForget
        run.record.toForget = nil
        run.record.conversations = run.record.conversations.filter { conversation in
            do {
                _ = try ConversationDeletion.erase(conversation, erasedAt: record.erasedAt, root: local.conversationsURL, writesMarker: false)
                return false
            } catch {
                Logger.app.errorFile("[Erase] cannot erase \(SyncLog.name(conversation.listId)): \(error.logCode)")
                return true
            }
        }
        Self.removeEmptyFolders(of: record, in: local.conversationsURL)
        var isOver = run.record.conversations.isEmpty && run.record.rest == nil
        // One that has to stay is not tried again at every launch.
        if isOver, let error = Self.eraseOldDatabasesOnQueue(of: record, in: local) { isOver = error is OldDatabaseKept }
        if isOver {
            try EraseRecordStore.remove(for: local, token: nil)
        } else {
            try EraseRecordStore.save(run.record, for: local)
        }
        let gone = Set(record.conversations.map(\.listId)).subtracting(run.record.conversations.map(\.listId))
        Task { [self] in
            if let toForget { await reloadModels(erased: toForget) }
            await MainActor.run {
                let manager = ConversationManager.shared
                manager.forgetUnsent { gone.contains($0.lowercased()) && !manager.conversationExists($0) }
            }
        }
        return run.record.itemPaths
    }

    /// Closed right after the tap, nothing says yet that the old database and the old iCloud history are erased, too. Before
    /// anything of them goes into this iCloud.
    private func noteOldDataErased(in local: any DataArea) throws {
        guard var record = try EraseRecordStore.record(for: local, token: nil), record.isOnlyAskedFor == true, !local.access.isReadOnly else { return }
        let coordinator = DataAreaMigrationCoordinator.shared
        _ = try coordinator.endLegacyPullBeforeEraseOnQueue(for: local)
        _ = try coordinator.markOldDatabaseErasedOnQueue(
            for: local, token: record.historyToken, user: record.historyUser, asked: record.oldDatabase,
        )
        record.isOnlyAskedFor = nil
        record.findPackages(root: local.conversationsURL)
        try EraseRecordStore.save(record, for: local)
    }

    /// The conversations in the list are gone for the app at once, also one that is open.
    private func hide(_ run: Run) async {
        let times = run.record.deletionTimes
        ConversationsBeingErased.set(run.record, root: run.area.conversationsURL)
        await MainActor.run {
            for id in times.keys {
                guard let session = ConversationSessionManager.shared.cachedSession(for: id) else { continue }
                session.engine?.close(keepingDraft: true)
                session.cancelCurrentTask {}
                ConversationSessionManager.shared.invalidateSession(for: id)
            }
            if let selected = ChatSelection.shared.latestSelection.identifier, times[selected.lowercased()] != nil {
                ChatSelection.shared.select(.none)
            }
            ConversationManager.shared.files.hide(times)
            ConversationManager.shared.scanAll()
        }
        await DataAreaQueue.drainAllQueues()
    }

    /// Those whose last conversation is erased, except the ones a new conversation may be put into right now.
    private static func removeEmptyFolders(of record: EraseRecord, in root: URL) {
        func day(_ package: String) -> String { (package as NSString).deletingLastPathComponent }
        let now = ConversationTimestamp.milliseconds(of: Date())
        let inUse = Set([-86_400_000, 0, 86_400_000].map { day(ConversationPackage.relativePath(conversationId: "", creationMilliseconds: now + $0)) })
        for folder in Set(record.conversations.compactMap { $0.package.map(day) }).subtracting(inUse) where !folder.isEmpty {
            _ = rmdir(root.appendingPathComponent(folder).path)
        }
        let months = Set(inUse.map(day))
        for month in Set(record.conversations.compactMap { $0.package.map { day(day($0)) } }).subtracting(months) where !month.isEmpty {
            _ = rmdir(root.appendingPathComponent(month).path)
        }
    }

    // MARK: Internals

    /// The data area is in use again, with its list.
    private func attach(_ area: any DataArea, listed ids: [Conversation.ID]) async {
        await ConversationManager.switchDataArea(to: area)
        await SmallFilesCoordinator.shared.activate(area: area)
        await DataMaintenance.reloadAfterErase(erasedConversations: ids)
    }

    private func checkAccess(of area: any DataArea) throws {
        guard case let .readOnly(version) = area.access else { return }
        throw DataAreaError.readOnly(path: area.rootURL.path, formatVersion: version)
    }

    private func checkAccount(_ run: Run) throws {
        guard run.area.kind == .iCloud, let token = run.token else { return }
        guard DataAreaAccountIdentity.tokensEqual(token, FDConvDataArea.accountToken) else { throw AccountChanged() }
    }

    /// The account can change while it runs.
    private func isCurrent(_ area: any DataArea) -> Bool {
        FDConvDataArea.activeArea !== area || FDConvDataArea.isStillCurrent(area)
    }

    /// The data on this device is no account's.
    private static func token(_ token: Data?, of area: any DataArea) -> Data? { area.kind == .iCloud ? token : nil }

    private static func namesOfLocalModels() -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: DataMaintenance.localModelDirProvider().path))?.sorted() ?? []
    }

    private static func start(_ record: EraseRecord? = nil) -> Progress {
        Progress(
            step: record != nil && record?.rest == nil ? .conversations : .models, total: record?.conversations.count ?? 0,
            isSynced: DataMaintenance.resolveActiveDataArea()?.kind == .iCloud,
        )
    }

    /// False while something is erased.
    private func begin(_ start: Progress) -> Bool {
        let isFree = state.withLock { s in
            guard s.progress?.isRunning != true else { return false }
            s.progress = start
            return true
        }
        if isFree { publish() }
        return isFree
    }

    /// `left` is in a data area that is not in use any more.
    private func forget(_ left: EraseRecord?) {
        guard left != nil else { return }
        state.withLock { ($0.left, $0.progress) = (nil, nil) }
        publish()
    }

    /// Tells how it went, also when `work` fails before anything was erased.
    private func reporting(_ start: Progress, _ work: () async throws -> Void) async throws {
        state.withLock { $0.progress = start }
        publish()
        do { try await work() } catch {
            let isUntold = state.withLock { $0.progress?.isRunning == true }
            if isUntold { update { $0.step = .failed(left: nil) } }
            throw error
        }
    }

    private func update(_ change: @Sendable (inout Progress) -> Void) {
        state.withLock { s in
            guard var progress = s.progress else { return }
            change(&progress)
            s.progress = progress
        }
        publish()
    }

    /// Several changes in a row are sent as one.
    private func publish() {
        if Thread.isMainThread { return send() }
        let isWaiting = state.withLock { s in
            defer { s.isPublishing = true }
            return s.isPublishing
        }
        guard !isWaiting else { return }
        DispatchQueue.main.async { [self] in send() }
    }

    private func send() {
        let latest = state.withLock { s in
            s.isPublishing = false
            return s.progress
        }
        if progress.value != latest { progress.send(latest) }
    }

    // MARK: Tests

    func waitUntilOverForTesting() async {
        await state.withLock { $0.goingOn }?.value
    }

    func resetForTesting() async {
        await waitUntilOverForTesting()
        state.withLock { $0 = State() }
        publish()
    }
}
