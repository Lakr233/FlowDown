import CloudKit
import Digger
import Foundation
import Logger
import os
import Storage
import UIKit
import ZIPFoundation

enum DataMaintenance {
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
        let erased = await ConversationManager.shared.endAllRepliesBeforeErase()
        do { try sdb.eraseAllData() } catch {
            await reloadAfterErase(erasedConversations: erased)
            throw error
        }
        removeContents(of: ModelManager.shared.localModelDir)
        try? EvaluationSessionManager.shared.deleteAll()
        await reloadAfterErase(erasedConversations: erased)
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

    static func deleteICloudData(timeout: Duration = .seconds(60)) async throws {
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

    @MainActor
    static func reset() async {
        try? await syncEngine.stopSyncIfNeeded()
        SyncEngine.resetCachedState()
        cleanCaches()
        ConversationManager.shared.clearRichEditorObject()
        resetSettings(defaults: .standard, domain: Bundle.main.bundleIdentifier!)
        removeAppFiles(keeping: [sdb.databaseDir])
        sdb.reset()
        terminateApplication()
    }

    @MainActor
    static func recoverDatabase(from candidate: DatabaseRecovery.Candidate) async {
        try? await syncEngine.stopSyncIfNeeded()
        SyncEngine.resetCachedState()
        DatabaseRecovery.main.schedule(candidate)
        terminateApplication()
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
}

enum DataMaintenanceError: LocalizedError {
    case iCloudDeletionTimedOut
    var errorDescription: String? { String(localized: "Operation timed out.") }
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

    static func install() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in MainActor.assumeIsolated { begin() } },
            center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { _ in MainActor.assumeIsolated { current?.cancelled.withLock { $0 = true } } },
        ]
    }

    private static func begin() {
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
