import Darwin
import Foundation
import Logger
import Storage

/// Cooperative cross-process exclusive file lock (`flock`) serializing OAuth token refreshes and expiration writes
/// across the FlowDown app and `FlowDownTranslationProvider` extension without blocking Swift's cooperative thread pool.
enum SubscriptionCrossProcessLock {
    static let retryInterval: Duration = .milliseconds(15)
    static let defaultTimeout: Duration = .seconds(35)

    static func lockFileURL(for accountID: String, in directory: URL) -> URL {
        let sanitized = accountID
            .lowercased()
            .map { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") ? $0 : "_" }
        return directory.appendingPathComponent("subscription-\(String(sanitized)).lock", isDirectory: false)
    }

    static func withAccountLock<Value: Sendable>(
        accountID: String,
        directory: URL?,
        timeout: Duration = defaultTimeout,
        proceedOnTimeout: Bool = false,
        operation: @Sendable () async throws -> Value,
    ) async throws -> Value {
        try Task.checkCancellation()
        guard let directory else { return try await operation() }
        do {
            try AppGroup.ensureDirectoryExcludedFromBackup(directory)
        } catch {
            Logger.network.errorFile("[Subscription] cannot prepare lock directory: \(error.logCode)")
            return try await operation()
        }

        let lockURL = lockFileURL(for: accountID, in: directory)
        let deadline = ContinuousClock.now + timeout
        var lockedFD: Int32 = -1

        while lockedFD < 0 {
            try Task.checkCancellation()
            let fd = open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, S_IRUSR | S_IWUSR)
            guard fd >= 0 else {
                Logger.network.errorFile("[Subscription] cannot open account lock file: errno \(errno)")
                return try await operation()
            }

            var acquired = false
            while true {
                if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                    acquired = true
                    break
                }
                let err = errno
                if err == EINTR { continue }
                if err != EWOULDBLOCK, err != EAGAIN {
                    Logger.network.errorFile("[Subscription] account flock failed: errno \(err)")
                    break
                }
                if ContinuousClock.now >= deadline {
                    close(fd)
                    Logger.network.errorFile("[Subscription] account flock timed out")
                    if proceedOnTimeout { return try await operation() }
                    throw URLError(.timedOut)
                }
                do {
                    try Task.checkCancellation()
                    let remaining = ContinuousClock.now.duration(to: deadline)
                    let step = remaining < retryInterval ? max(.milliseconds(1), remaining) : retryInterval
                    try await Task.sleep(for: step)
                } catch {
                    close(fd)
                    throw error
                }
            }

            guard acquired else {
                close(fd)
                return try await operation()
            }

            // Guard against a concurrent reset/erase unlinking the lock file while we were waiting on `fd`.
            var fdStat = stat()
            var pathStat = stat()
            if fstat(fd, &fdStat) == 0,
               stat(lockURL.path, &pathStat) == 0,
               fdStat.st_dev == pathStat.st_dev,
               fdStat.st_ino == pathStat.st_ino
            {
                lockedFD = fd
            } else {
                _ = flock(fd, LOCK_UN)
                close(fd)
                if ContinuousClock.now >= deadline {
                    Logger.network.errorFile("[Subscription] account flock inode verification timed out")
                    if proceedOnTimeout { return try await operation() }
                    throw URLError(.timedOut)
                }
            }
        }

        defer {
            _ = flock(lockedFD, LOCK_UN)
            close(lockedFD)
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
