import Darwin
import Foundation
import Logger
import Storage

/// Cooperative cross-process exclusive file lock (`flock`) serializing OAuth token refreshes and expiration writes
/// across the FlowDown app and `FlowDownTranslationProvider` extension without blocking Swift's cooperative thread pool.
enum SubscriptionCrossProcessLock {
    static let retryInterval: Duration = .milliseconds(15)

    static func lockFileURL(for accountID: String, in directory: URL) -> URL {
        let sanitized = accountID
            .lowercased()
            .map { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") ? $0 : "_" }
        return directory.appendingPathComponent("subscription-\(String(sanitized)).lock", isDirectory: false)
    }

    static func withAccountLock<Value: Sendable>(
        accountID: String,
        directory: URL?,
        operation: @Sendable () async throws -> Value,
    ) async throws -> Value {
        guard let directory else { return try await operation() }
        do {
            try AppGroup.ensureDirectoryExcludedFromBackup(directory)
        } catch {
            Logger.network.errorFile("[Subscription] cannot prepare lock directory: \(error.logCode)")
            return try await operation()
        }

        let lockURL = lockFileURL(for: accountID, in: directory)
        let fd = open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard fd >= 0 else {
            Logger.network.errorFile("[Subscription] cannot open account lock file: errno \(errno)")
            return try await operation()
        }
        defer {
            _ = flock(fd, LOCK_UN)
            close(fd)
        }

        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let err = errno
            if err == EINTR { continue }
            if err != EWOULDBLOCK, err != EAGAIN {
                Logger.network.errorFile("[Subscription] account flock failed: errno \(err)")
                break
            }
            try Task.checkCancellation()
            try await Task.sleep(for: retryInterval)
        }

        try Task.checkCancellation()
        return try await operation()
    }
}

/// Cross-process Darwin notification bridge notifying the main app when credentials are updated or invalidated.
enum SubscriptionCrossProcessNotify {
    static func postStateDidChange(name: String = AppGroup.subscriptionStateDidChangeNotification) {
        FileProviderDarwinNotify.post(name: name)
    }

    static func observeStateDidChange(
        name: String = AppGroup.subscriptionStateDidChangeNotification,
        handler: @escaping @Sendable () -> Void,
    ) -> FileProviderDarwinNotify.Observer {
        FileProviderDarwinNotify.Observer(name: name, handler: handler)
    }
}
