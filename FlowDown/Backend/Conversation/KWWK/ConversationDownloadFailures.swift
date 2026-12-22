import Combine
import Foundation
import os
import Storage

/// Why iCloud could not download a conversation's package, per package, as `ConversationDownloadRequester` reports it
/// (`ubiquitousItemDownloadingErrorKey`, or the error asking for it threw; Ato 6193). The conversation list shows it as
/// the row's red dot with the reason (`SidebarConversationRowStatus.downloadFailed`); it clears once a request goes
/// through or the package arrives.
final class ConversationDownloadFailures: @unchecked Sendable {
    static let shared = ConversationDownloadFailures()

    /// Sent on the main thread when a failure appears, changes or clears.
    let changed = PassthroughSubject<Void, Never>()

    private let byPackage = OSAllocatedUnfairLock<[String: String]>(initialState: [:])

    private init() {}

    /// Starts listening to the requesters (once; the app's launch, the list and opening a conversation call it).
    func install() {
        _ = Self.installed
    }

    private static let installed: Void = {
        ConversationDownloadRequester.failureObserver = { key, failure in
            ConversationDownloadFailures.shared.set(failure, forPackageKey: key)
        }
    }()

    /// Records the failure of the package at `key` (`ConversationDownloadRequester.packageKey`), or clears it.
    func set(_ failure: String?, forPackageKey key: String) {
        let changed = byPackage.withLock { failures -> Bool in
            guard failures[key] != failure else { return false }
            if let failure { failures[key] = failure } else { failures.removeValue(forKey: key) }
            return true
        }
        guard changed else { return }
        DispatchQueue.main.async { self.changed.send() }
    }

    /// The failure of a conversation's package, from the list's in-memory index (no disk I/O); nil when none.
    func failure(for id: Conversation.ID) -> String? {
        guard byPackage.withLock({ !$0.isEmpty }),
              let root = FDConvSession.packageRootWithoutWaiting(),
              let path = ConversationManager.shared.packageRelativePath(for: id), !path.isEmpty
        else { return nil }
        let key = ConversationDownloadRequester.packageKey(root.appendingPathComponent(path, isDirectory: true))
        return byPackage.withLock { $0[key] }
    }

    /// Forgets every failure (tests).
    func reset() {
        byPackage.withLock { $0.removeAll() }
    }
}
