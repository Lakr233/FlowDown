//
//  DataMaintenance.swift
//  FlowDown
//
//  What Clean Up, Erase All Data and Reset on the Maintenance page do.
//

import CloudKit
import Digger
import Foundation
import Logger
import Storage

enum DataMaintenance {
    // MARK: - Clean Up

    /// Clears the caches, the temporary directory and the unsent drafts.
    ///
    /// Conversations, the rest of the data and the settings stay.
    @MainActor
    static func cleanUp() {
        cleanCaches()
        // The sync engine keeps the payloads of the records it is sending there.
        removeContents(of: FileManager.default.temporaryDirectory, keeping: [SyncEngine.temporaryDirectory])
        ConversationManager.shared.removeAllEditorObjects()
    }

    /// Clears the download caches, partial downloads included, and the logs.
    static func cleanCaches() {
        DiggerCache.cleanDownloadFiles()
        DiggerCache.cleanDownloadTempFiles()
        LogStore.shared.clear()
        LogStore.shared.clearLegacyCacheDirectory()
    }

    /// Removes everything inside the directory and keeps the directory and the listed items in it.
    ///
    /// Symbolic links, which the system places in a Mac app's container, stay as well.
    static func removeContents(of directory: URL, keeping kept: [URL] = []) {
        let fileManager = FileManager.default
        let keptPaths = Set(kept.map(\.standardizedFileURL.path))
        let items = (try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isSymbolicLinkKey],
        )) ?? []
        for item in items where !keptPaths.contains(item.standardizedFileURL.path) {
            if (try? item.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true {
                continue
            }
            try? fileManager.removeItem(at: item)
        }
    }

    // MARK: - Erase All Data

    /// Erases every row that syncs, see `Storage.eraseAllData()`, the downloaded local models and
    /// the evaluation results, and reloads what shows them.
    ///
    /// With iCloud Sync on, the deletions reach the other devices. Settings stay.
    static func eraseAllData() async throws {
        // A reply still running would write its message back after the erase.
        let erased = await ConversationManager.shared.endAllRepliesBeforeErase()
        do {
            try sdb.eraseAllData()
        } catch {
            await reloadAfterErase(erasedConversations: erased)
            throw error
        }
        removeLocalModels()
        try? EvaluationSessionManager.shared.deleteAll()
        await reloadAfterErase(erasedConversations: erased)
    }

    /// Removes the downloaded local models. A download still running is left alone.
    static func removeLocalModels() {
        removeContents(of: ModelManager.shared.localModelDir)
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

    // MARK: - Reset

    /// Deletes the FlowDown zone in iCloud and waits until iCloud confirms it.
    ///
    /// The data on this device stays; the caller resets it next.
    static func deleteICloudData(timeout: Duration = .seconds(60)) async throws {
        let confirmation = ZoneDeletionConfirmation()
        let observer = NotificationCenter.default.addObserver(
            forName: SyncEngine.ServerDataDeleted,
            object: nil,
            queue: nil,
        ) { notification in
            if notification.userInfo?["success"] as? Bool == true {
                confirmation.finish(.success(()))
            } else {
                let error = notification.userInfo?["error"] as? Error ?? CKError(.internalError)
                confirmation.finish(.failure(error))
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        try await syncEngine.deleteServerData()
        try await confirmation.wait(timeout: timeout)
    }

    /// Returns this device to a fresh install, then quits.
    ///
    /// The database is deleted as a file and nothing is uploaded, so iCloud and the other devices
    /// keep their data, and turning iCloud Sync on again downloads it. Delete the iCloud data
    /// first to remove it there as well.
    @MainActor
    static func reset() async {
        // Stop sync first, so that it holds no database connection when the database closes.
        try? await syncEngine.stopSyncIfNeeded()
        SyncEngine.resetCachedState()
        cleanCaches()
        // The drafts are saved a second after each change; there is nothing left to save.
        ConversationManager.shared.clearRichEditorObject()
        // After stopping sync, which writes the last sync date.
        resetSettings(defaults: .standard, domain: Bundle.main.bundleIdentifier!)
        // Before the database closes, which quits the app a second later.
        removeAppFiles(keeping: [sdb.databaseDir])

        // Releases the database connection on the main thread and deletes its files.
        sdb.reset()
        terminateApplication()
    }

    // MARK: - Recover Database

    /// Puts a database that an open set aside in place of the one in use at the next launch, then quits.
    ///
    /// The one in use is kept as `<base name>+Replaced+<timestamp>.db`, see `DatabaseRecovery`.
    /// The files move only at the next launch, before the database opens, so none of them is open.
    @MainActor
    static func recoverDatabase(from candidate: DatabaseRecovery.Candidate) async {
        // Stop sync first, so that it writes nothing more to the database in use.
        try? await syncEngine.stopSyncIfNeeded()
        // The recovered database has not seen what sync fetched since it was set aside, so sync
        // starts over and fetches everything, as after an import.
        SyncEngine.resetCachedState()
        DatabaseRecovery.main.schedule(candidate)
        terminateApplication()
    }

    /// Removes every setting stored in the domain: the ConfigurableKit values, the iCloud Sync
    /// switch and its engine state, the unsent drafts, the device identifier and the rest of the
    /// app's defaults.
    static func resetSettings(defaults: UserDefaults, domain: String) {
        defaults.removePersistentDomain(forName: domain)
        defaults.synchronize()
    }

    /// Removes the files the app keeps: Documents (the local models, the database unless kept),
    /// Library apart from the preferences that `resetSettings` clears, and the temporary directory.
    static func removeAppFiles(
        documents: [URL] = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask),
        library: [URL] = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask),
        temporary: URL = FileManager.default.temporaryDirectory,
        keeping kept: [URL] = [],
    ) {
        let preferences = library.map { $0.appendingPathComponent("Preferences", isDirectory: true) }
        for directory in documents + library + [temporary] {
            removeContents(of: directory, keeping: preferences + kept)
        }
    }
}

enum DataMaintenanceError: LocalizedError {
    /// iCloud did not confirm the deletion of the zone in time.
    case iCloudDeletionTimedOut

    var errorDescription: String? {
        switch self {
        case .iCloudDeletionTimedOut:
            String(localized: "Operation timed out.")
        }
    }
}

/// The outcome of one zone deletion, which arrives as a notification and may come before anyone waits for it.
private final class ZoneDeletionConfirmation: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<Void, Error>?
    private var continuation: CheckedContinuation<Void, Error>?

    func finish(_ outcome: Result<Void, Error>) {
        lock.lock()
        guard result == nil else {
            lock.unlock()
            return
        }
        result = outcome
        let continuation = continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(with: outcome)
    }

    func wait(timeout: Duration) async throws {
        let timer = Task { [weak self] in
            try await Task.sleep(for: timeout)
            self?.finish(.failure(DataMaintenanceError.iCloudDeletionTimedOut))
        }
        defer { timer.cancel() }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            lock.lock()
            if let result {
                lock.unlock()
                continuation.resume(with: result)
                return
            }
            self.continuation = continuation
            lock.unlock()
        }
    }
}
