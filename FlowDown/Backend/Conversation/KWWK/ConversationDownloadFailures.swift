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

    /// Sent on the main thread (coalesced across bursts) when one or more failures appear, change, or clear.
    let changed = PassthroughSubject<Void, Never>()

    private struct State {
        var byPackage: [String: String] = [:]
        var notifyScheduled = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    private init() {}

    /// Starts listening to the requesters (once; the app's launch, the list and opening a conversation call it).
    func install() {
        _ = Self.installed
    }

    private static let installed: Void = {
        ConversationDownloadRequester.failureBatchObserver = { updates in
            ConversationDownloadFailures.shared.applyBatch(updates)
        }
    }()

    /// Records the failure of the package at `key` (`ConversationDownloadRequester.packageKey`), or clears it.
    func set(_ failure: String?, forPackageKey key: String) {
        applyBatch([key: failure])
    }

    /// Applies a batch of failure updates under a single lock and coalesces main-thread `changed` delivery.
    func applyBatch(_ updates: [String: String?]) {
        guard !updates.isEmpty else { return }
        let shouldNotify = state.withLock { s -> Bool in
            var anyChanged = false
            for (key, failure) in updates {
                if s.byPackage[key] != failure {
                    if let failure {
                        s.byPackage[key] = failure
                    } else {
                        s.byPackage.removeValue(forKey: key)
                    }
                    anyChanged = true
                }
            }
            guard anyChanged, !s.notifyScheduled else { return false }
            s.notifyScheduled = true
            return true
        }
        guard shouldNotify else { return }
        DispatchQueue.main.async {
            self.state.withLock { $0.notifyScheduled = false }
            self.changed.send()
        }
    }

    /// The failure of a conversation's package, from the list's in-memory index (no disk I/O); nil when none.
    func failure(for id: Conversation.ID) -> String? {
        guard state.withLock({ !$0.byPackage.isEmpty }),
              let root = FDConvSession.packageRootWithoutWaiting(),
              let path = ConversationManager.shared.packageRelativePath(for: id), !path.isEmpty
        else { return nil }
        let key = ConversationDownloadRequester.packageKey(root.appendingPathComponent(path, isDirectory: true))
        return state.withLock { $0.byPackage[key] }
    }

    /// Forgets every failure (tests).
    func reset() {
        state.withLock { s in
            s.byPackage.removeAll()
            s.notifyScheduled = false
        }
    }
}
