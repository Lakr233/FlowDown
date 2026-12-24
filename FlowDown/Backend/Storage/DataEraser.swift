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
            /// `left` conversations are still there, or something else is (nil).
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
        try await reporting(Self.start()) { [self] in
            try await DataAreaSwitchCoordinator.shared.runSerializedOperation { [self] in
                let run = try await eraseModelsAndConversationList()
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

    /// `area` is about to be opened. Whether there is something to go on with (`goOnAfterOpening`).
    func willOpen(_ area: any DataArea, token: Data?) -> Bool {
        var record: EraseRecord?, isLeftOnThisDevice = false
        do {
            record = area.access.isReadOnly ? nil : try EraseRecordStore.record(for: area, token: Self.token(token, of: area))
            isLeftOnThisDevice = try area.kind == .iCloud && EraseRecordStore.hasRecordOfThisDevice(beside: area)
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
                do {
                    if left != nil { try await startAgain(run) }
                    await hide(run)
                    if record.rest != nil {
                        try await DataAreaQueue.shared.perform { [self] in try eraseListedModelsOnQueue(run, isRetry: left != nil) }
                        await reloadModels(erased: record.rest?.smallFiles ?? [])
                    }
                } catch let error as AccountChanged {
                    // It goes on when the account is back.
                    forget(run.record)
                    throw error
                } catch {
                    await end(run, left: run.record.conversations, wentOn: [])
                    throw error
                }
                try await eraseConversations(run)
            }
        }
    }

    // MARK: Models and the Rest

    private func eraseModelsAndConversationList() async throws -> Run {
        let coordinator = DataAreaMigrationCoordinator.shared
        await coordinator.stopAndWait()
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
        let makeRecord: @Sendable () -> EraseRecord = { [known, oldSmallFiles] in
            EraseRecord.everything(
                in: area, token: token, erasedAt: ConversationTimestamp.milliseconds(of: Date()), listed: known,
                alsoSmallFiles: oldSmallFiles, localModels: Self.namesOfLocalModels(),
            )
        }
        do {
            // Before anything goes: nothing can be erased there.
            try checkAccess(of: area)
        } catch {
            let record = try await DataAreaQueue.shared.perform(makeRecord)
            state.withLock { $0.left = record }
            throw error
        }
        await FilesRequestRunner.shared.wipe()
        defer { FilesCopyKeeper.shared.resume() }
        _ = await ConversationManager.shared.endAllRepliesBeforeErase()
        await MainActor.run {
            ChatSelection.shared.select(.none)
            // The drafts go with their conversations.
            ConversationSessionManager.shared.closeAndInvalidateAllSessions(keepingDrafts: true)
        }
        await files.resetAndStopReconciler()
        await SmallFilesCoordinator.shared.deactivate()
        await DataAreaQueue.drainAllQueues()

        let run = try await Run(area: area, token: token, record: DataAreaQueue.shared.perform(makeRecord))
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
        await DataMaintenance.forgetModelsAndServers(models: { _ in true }, servers: { _ in true })
        #if !targetEnvironment(macCatalyst)
            SharedFilesDomain.signalChanges()
        #endif
        _ = await DataAreaSyncStatusMonitor.shared.refreshNow()
        return run
    }

    /// Everything but the conversations, with nothing in use. Whatever does not tell how old it is may be erased here only.
    private func eraseModelsOnQueue(_ run: Run) throws {
        try checkAccount(run)
        try beginOnQueue(run)
        eraseWithoutListOnQueue()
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
        DataMaintenance.removeContents(of: DataMaintenance.localModelDirProvider())
        eraseLocalStateOnQueue(run)
        try modelsAreErasedOnQueue(run)
        DataAreaMigrationCoordinator.shared.markMigrationCompletedAfterEraseOnQueue(for: run.area)
    }

    /// The same when something can be new since: only what is in the list, and was not written again.
    private func eraseListedModelsOnQueue(_ run: Run, isRetry: Bool = false) throws {
        guard let rest = run.record.rest else { return }
        let erasedAt = run.record.erasedAt
        let newer = try DataAreaSwitchCoordinator.shared.eraseWaitingMoveOnQueue(for: run.area, listedIn: run.record) { run.isConversationErased = true }
        let names = rest.smallFiles.filter { name in
            guard !newer.contains(name.lowercased()), let file = SmallFileKind.parseMarkerName(name) else { return false }
            return !EraseRecord.isNewer(file.kind.fileURL(in: run.area, id: file.id), than: erasedAt)
        }
        if isRetry { eraseWithoutListOnQueue(notNewerThan: erasedAt, models: Self.ids(.model, in: names)) }
        try eraseSmallFilesOnQueue(run, names: names)
        try checkAccount(run)
        let store = DataMaintenance.secretStore, isSynced = run.area.kind == .iCloud
        for case let (kind, id)? in names.map(SmallFileKind.parseMarkerName) {
            switch kind {
            case .model: try isSynced ? store.deleteModelSecret(for: id) : store.deleteLocalFallbackModelSecret(for: id)
            case .mcp: try isSynced ? store.deleteMCPHeader(for: id) : store.deleteLocalFallbackMCPHeader(for: id)
            case .template: break
            }
        }
        let localModels = DataMaintenance.localModelDirProvider()
        for name in rest.localModels {
            let folder = localModels.appendingPathComponent(name)
            if !EraseRecord.isNewer(folder, than: erasedAt) { try? FileManager.default.removeItem(at: folder) }
        }
        try modelsAreErasedOnQueue(run)
    }

    /// Before the first file goes: when the app is closed halfway, or the rest cannot be erased, what is gone would come back
    /// from the old database or the previous iCloud, and nothing would know what is left to erase.
    private func beginOnQueue(_ run: Run) throws {
        let takeBackEndOfPull = try DataAreaMigrationCoordinator.shared.endLegacyPullBeforeEraseOnQueue(for: run.area)
        run.takeBack = takeBackEndOfPull
        let takeBackErasedMark = try DataAreaMigrationCoordinator.shared.markOldDatabaseErasedOnQueue(for: run.area)
        run.takeBack = {
            takeBackErasedMark()
            takeBackEndOfPull()
        }
        try EraseRecordStore.save(run.record, for: run.area)
    }

    private func startAgain(_ run: Run) async throws {
        await DataAreaMigrationCoordinator.shared.stopAndWait()
        try checkAccess(of: run.area)
        try await DataAreaQueue.shared.perform { [self] in
            try beginOnQueue(run)
            DataAreaMigrationCoordinator.shared.markMigrationCompletedAfterEraseOnQueue(for: run.area)
        }
    }

    /// `time`: nothing that was made or went on since. `models` are erased, by their lowercased ids: what other apps get to know
    /// of them is written again with every change of the list.
    private func eraseWithoutListOnQueue(notNewerThan time: Int64? = nil, models: Set<String> = []) {
        try? DataMaintenance.evaluationDeleteHandler(time)
        HubModelDownloader.removeUnfinishedDownloads(in: DataMaintenance.localModelDownloadTempDirProvider(), notNewerThan: time)
        guard let appGroupModels = DataMaintenance.appGroupCloudModelsURL() else { return }
        DataMaintenance.removeContents(of: appGroupModels, notNewerThan: time)
        for file in (try? FileManager.default.contentsOfDirectory(at: appGroupModels, includingPropertiesForKeys: nil)) ?? []
            where models.contains(file.deletingPathExtension().lastPathComponent.lowercased())
        {
            try? FileManager.default.removeItem(at: file)
        }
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

    /// What this device keeps beside the data area, but nothing of a conversation in the list: that goes with it.
    private func eraseLocalStateOnQueue(_ run: Run) {
        let root = run.area.conversationsURL
        let manager = FileManager.default
        let folder = DataAreaRegistry.localFolder(for: run.area) ?? FDConvStore.localStateFolder(forRoot: root)
        let edits = PendingConversationEdits.fileURL(root: root)
        do { try PendingConversationEdits.removeAll(exceptOf: run.record.conversations, in: edits) } catch {
            PendingConversationEdits.forgetUnstored(in: edits)
            Logger.app.errorFile("[Erase] cannot remove pending edits: \(error.logCode)")
        }
        // A conversation that stays is noted in it again when it is read.
        try? manager.removeItem(at: folder.appendingPathComponent(AttachmentCleanup.fileName))
        let deletions = FDConvStore.pendingDeletionsURL(root: root)
        if FDConvStore.pendingDeletions(in: deletions).isEmpty { try? manager.removeItem(at: deletions) }
        let ids = Set(run.record.conversations.compactMap(\.id))
        for entry in (try? manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] {
            let name = entry.lastPathComponent
            if name == FDConvStore.replyDraftsFolderName {
                let drafts = (try? manager.contentsOfDirectory(at: entry, includingPropertiesForKeys: nil)) ?? []
                DataMaintenance.removeContents(of: entry, keeping: drafts.filter { draft in
                    draft.lastPathComponent.split(separator: ".").first.map { ids.contains($0.lowercased()) } ?? false
                })
            } else if name == LocalSecretFailures.fileName || [
                FDConvStore.pendingDeletionsFileName, PendingConversationEdits.fileName, LocalSecretFailures.fileName,
            ].contains(where: { name.hasPrefix("\($0).corrupt-") }) {
                try? manager.removeItem(at: entry)
            }
        }
        let index = ConversationIndex.defaultFileURL(for: run.area)
        for suffix in ["", "-wal", "-shm"] { try? manager.removeItem(at: URL(fileURLWithPath: index.path + suffix)) }
    }

    private func modelsAreErasedOnQueue(_ run: Run) throws {
        var record = run.record
        record.rest = nil
        try EraseRecordStore.save(record, for: run.area)
        run.record = record
    }

    /// Lowercased ids of the kind, from names of small files.
    private static func ids(_ kind: SmallFileKind, in names: [String]) -> Set<String> {
        Set(names.compactMap { kind.parseFileName($0)?.lowercased() })
    }

    private func reloadModels(erased names: [String]) async {
        await SmallFilesCoordinator.shared.reloadNow()
        let gone = names.filter { name in
            guard let area = SmallFilesCoordinator.shared.activeArea, let file = SmallFileKind.parseMarkerName(name) else { return true }
            return area.status(of: file.kind.fileURL(in: area, id: file.id)) == .missing
        }
        let models = Self.ids(.model, in: gone), servers = Self.ids(.mcp, in: gone)
        await DataMaintenance.forgetModelsAndServers(models: { models.contains($0) }, servers: { servers.contains($0) })
        await MainActor.run { ModelManager.shared.localModels.send(ModelManager.shared.scanLocalModels()) }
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
        await end(run, left: left, wentOn: wentOn)
        if let failure { throw failure }
    }

    /// What is still there comes back into the list. `isClosed`: the data area is not in use.
    private func end(
        _ run: Run, left: [EraseRecord.Conversation], wentOn: [EraseRecord.Conversation], isClosed: Bool = false,
        listed: [Conversation.ID] = [],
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
            try EraseRecordStore.remove(for: area, token: run.token)
            if area.kind == .local, !isFailed, wentOn.isEmpty {
                // Nothing is left on this device that could wait for an iCloud account.
                try await DataAreaQueue.shared.perform { try DataAreaSwitchCoordinator.shared.eraseWaitingMoveOnQueue(for: area) }
            }
        } catch {
            Logger.app.errorFile("[Erase] cannot store that it is over: \(error.logCode)")
        }
        ConversationsBeingErased.set(nil, root: root)
        if isClosed {
            await attach(area, listed: listed)
        } else if !back.isEmpty {
            let files = ConversationManager.shared.files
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
        let isRestLeft = record.rest != nil
        state.withLock { [record] in $0.left = isFailed ? record : nil }
        update { $0.step = isFailed ? .failed(left: isRestLeft ? nil : left.count) : .finished }
    }

    // MARK: On This Device, With iCloud in Use

    /// iCloud was not there when everything was erased, the app was closed before the end, and now iCloud is there. As if the erase
    /// had ended before: the app does not show this data any more, and before anything of it goes into iCloud, the list is
    /// gone through. Returns what could not be erased, which stays in the list and on this device. On `DataAreaQueue`.
    func eraseLeftOnQueue(in local: any DataArea) throws -> Set<String> {
        guard let record = try EraseRecordStore.record(for: local, token: nil) else { return [] }
        guard !local.access.isReadOnly else { return record.itemPaths }
        let run = Run(area: local, token: nil, record: record)
        do { try eraseListedModelsOnQueue(run) } catch {
            Logger.app.errorFile("[Erase] cannot erase the models left on this device: \(error.logCode)")
        }
        run.record.conversations = record.conversations.filter { conversation in
            do {
                _ = try ConversationDeletion.erase(conversation, erasedAt: record.erasedAt, root: local.conversationsURL, writesMarker: false)
                return false
            } catch {
                Logger.app.errorFile("[Erase] cannot erase \(SyncLog.name(conversation.listId)): \(error.logCode)")
                return true
            }
        }
        Self.removeEmptyFolders(of: record, in: local.conversationsURL)
        if run.record.conversations.isEmpty, run.record.rest == nil {
            try EraseRecordStore.remove(for: local, token: nil)
        } else {
            try EraseRecordStore.save(run.record, for: local)
        }
        let gone = Set(record.conversations.map(\.listId)).subtracting(run.record.conversations.map(\.listId))
        Task { [self] in
            if let rest = record.rest { await reloadModels(erased: rest.smallFiles) }
            await MainActor.run {
                let manager = ConversationManager.shared
                manager.forgetUnsent { gone.contains($0.lowercased()) && !manager.conversationExists($0) }
            }
        }
        return run.record.itemPaths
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
