import CloudKit
import Foundation
import os

/// Recognizes iCloud storage quota and out-of-space errors across Cocoa, POSIX, and CloudKit error chains
/// (step 3, commit 6; mapping section 2 shared rules).
public enum DataAreaStorageQuotaError {
    public static func isQuotaError(_ error: Error?) -> Bool {
        guard let error else { return false }
        var visited = Set<ObjectIdentifier>()
        return matchesQuota(error as NSError, visited: &visited)
    }

    private static func matchesQuota(_ nsError: NSError, visited: inout Set<ObjectIdentifier>) -> Bool {
        let id = ObjectIdentifier(nsError)
        guard visited.insert(id).inserted else { return false }

        if nsError.domain == NSCocoaErrorDomain {
            let code = nsError.code
            if code == CocoaError.fileWriteOutOfSpace.rawValue
                || code == CocoaError.ubiquitousFileNotUploadedDueToQuota.rawValue
            {
                return true
            }
        }
        if nsError.domain == NSPOSIXErrorDomain {
            let code = Int32(nsError.code)
            if code == ENOSPC || code == EDQUOT {
                return true
            }
        }
        if nsError.domain == CKErrorDomain, nsError.code == CKError.quotaExceeded.rawValue {
            return true
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError,
           matchesQuota(underlying, visited: &visited)
        {
            return true
        }
        if let multiple = nsError.userInfo[NSMultipleUnderlyingErrorsKey] as? [NSError] {
            for child in multiple where matchesQuota(child, visited: &visited) {
                return true
            }
        }
        return false
    }
}

/// Tracks whether an active iCloud data area has encountered a storage-full quota error from either
/// `NSMetadataQuery` (`NSMetadataUbiquitousItemUploadingErrorKey`) or a coordinated write in `DataAreaFiles`.
public final class DataAreaStorageQuotaTracker: @unchecked Sendable {
    public static let shared = DataAreaStorageQuotaTracker()
    public static let didChangeNotification = Notification.Name("wiki.qaq.flowdown.dataArea.storageQuotaDidChange")

    private struct State {
        var writeQuotaRoots: Set<String> = []
        var metadataQuotaRoots: Set<String> = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    public init() {}

    /// Returns true if the given iCloud data area currently has an active storage-quota error.
    public func isStorageFull(for area: any DataArea) -> Bool {
        guard area.kind == .iCloud else { return false }
        return isStorageFull(atRootPath: area.rootURL.standardizedFileURL.path)
    }

    /// Returns true if `rootPath` currently has an active storage-quota error.
    public func isStorageFull(atRootPath rootPath: String) -> Bool {
        let normalized = URL(fileURLWithPath: rootPath).standardizedFileURL.path
        return state.withLock { s in
            s.writeQuotaRoots.contains(normalized) || s.metadataQuotaRoots.contains(normalized)
        }
    }

    /// Records a write error thrown during coordinated file access to `url`. Only records quota errors targeting
    /// a registered iCloud data area.
    public func recordWriteError(_ error: Error, for url: URL) {
        guard DataAreaStorageQuotaError.isQuotaError(error),
              let area = DataAreaRegistry.area(containing: url),
              area.kind == .iCloud
        else { return }
        let key = area.rootURL.standardizedFileURL.path
        let changed = state.withLock { $0.writeQuotaRoots.insert(key).inserted }
        if changed {
            Logger.database.errorFile("[DataArea] iCloud storage quota error on write: \(error.logCode)")
            postChanged()
        }
    }

    /// Clears any write-triggered quota error for `url`'s iCloud data area after a subsequent write succeeds.
    public func recordWriteSuccess(for url: URL) {
        let hasAny = state.withLock { !$0.writeQuotaRoots.isEmpty }
        guard hasAny, let area = DataAreaRegistry.area(containing: url) else { return }
        let key = area.rootURL.standardizedFileURL.path
        let changed = state.withLock { $0.writeQuotaRoots.remove(key) != nil }
        if changed { postChanged() }
    }

    /// Updates quota status reported by an `NSMetadataQuery` scan for the data area at `rootURL`.
    /// When `hasQuotaError` transitions to false and `clearWriteErrors` is true, clears prior write quota flags too.
    public func updateMetadataQuotaStatus(
        hasQuotaError: Bool,
        forAreaRoot rootURL: URL,
        clearWriteErrors: Bool = false,
    ) {
        let key = rootURL.standardizedFileURL.path
        let changed = state.withLock { s -> Bool in
            var didChange = false
            if hasQuotaError {
                if s.metadataQuotaRoots.insert(key).inserted { didChange = true }
            } else {
                if s.metadataQuotaRoots.remove(key) != nil { didChange = true }
                if clearWriteErrors, s.writeQuotaRoots.remove(key) != nil { didChange = true }
            }
            return didChange
        }
        if changed { postChanged() }
    }

    /// Clears all quota flags associated with `rootURL` (for example when leaving that iCloud area).
    public func clear(forAreaRoot rootURL: URL) {
        let key = rootURL.standardizedFileURL.path
        let changed = state.withLock { s -> Bool in
            let removedWrite = s.writeQuotaRoots.remove(key) != nil
            let removedMeta = s.metadataQuotaRoots.remove(key) != nil
            return removedWrite || removedMeta
        }
        if changed { postChanged() }
    }

    /// Clears all tracked quota states (tests).
    public func reset() {
        let changed = state.withLock { s -> Bool in
            let had = !s.writeQuotaRoots.isEmpty || !s.metadataQuotaRoots.isEmpty
            s.writeQuotaRoots.removeAll()
            s.metadataQuotaRoots.removeAll()
            return had
        }
        if changed { postChanged() }
    }

    private func postChanged() {
        DispatchQueue.global(qos: .userInitiated).async {
            NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
        }
    }
}

/// Number of conversation packages per iCloud data area that `NSMetadataQuery` reports as not yet uploaded
/// (`NSMetadataUbiquitousItemIsUploadedKey == false`). Display only: the sidebar status row reads it to say
/// "Uploading N conversations"; nothing in sync or storage logic depends on it.
public final class DataAreaUploadActivityTracker: @unchecked Sendable {
    public static let shared = DataAreaUploadActivityTracker()
    public static let didChangeNotification = Notification.Name("wiki.qaq.flowdown.dataArea.uploadActivityDidChange")

    private let counts = OSAllocatedUnfairLock(initialState: [String: Int]())

    public init() {}

    /// Pending conversation uploads for `area` (always 0 for local areas).
    public func pendingConversationCount(for area: any DataArea) -> Int {
        guard area.kind == .iCloud else { return 0 }
        return pendingConversationCount(atRootPath: area.rootURL.standardizedFileURL.path)
    }

    public func pendingConversationCount(atRootPath rootPath: String) -> Int {
        let key = URL(fileURLWithPath: rootPath).standardizedFileURL.path
        return counts.withLock { $0[key] ?? 0 }
    }

    /// Records the latest count reported by an `NSMetadataQuery` pass for the data area at `rootURL`.
    public func update(pendingConversationCount count: Int, forAreaRoot rootURL: URL) {
        let key = rootURL.standardizedFileURL.path
        let value = max(0, count)
        let changed = counts.withLock { s -> Bool in
            let old = s[key] ?? 0
            guard old != value else { return false }
            if value == 0 { s.removeValue(forKey: key) } else { s[key] = value }
            return true
        }
        if changed { postChanged() }
    }

    /// Clears all counts (tests).
    public func reset() {
        let changed = counts.withLock { s -> Bool in
            let had = !s.isEmpty
            s.removeAll()
            return had
        }
        if changed { postChanged() }
    }

    private func postChanged() {
        DispatchQueue.global(qos: .utility).async {
            NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
        }
    }
}
