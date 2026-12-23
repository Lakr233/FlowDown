#if !targetEnvironment(macCatalyst)

    import FileProvider
    import Foundation
    import os
    import Storage
    import UIKit

    /// Tells Files what to list again.
    ///
    /// While FlowDown answers, a conversation changes every few seconds, and Files lists all of them for each signal of the
    /// working set. So the folder that changed is signaled soon, and the working set at most twice a minute. The last change
    /// is always told: later by itself, or at once when the app goes to the background, where it may be suspended.
    final class FilesSignals: @unchecked Sendable {
        typealias Container = NSFileProviderItemIdentifier

        struct Clock {
            var now: () -> TimeInterval
            var after: (TimeInterval, @escaping () -> Void) -> Void

            static var system: Clock {
                let queue = DispatchQueue(label: "wiki.qaq.flowdown.files-signals", qos: .utility)
                return Clock(now: { ProcessInfo.processInfo.systemUptime }, after: { queue.asyncAfter(deadline: .now() + $0, execute: $1) })
            }
        }

        static let shared = FilesSignals { container in
            NSFileProviderManager(for: SharedFilesDomain.domain)?.signalEnumerator(for: container) { _ in }
        }

        /// The copy and the titles change one after the other for the same message.
        static let folderDelay: TimeInterval = 2
        static let workingSetInterval: TimeInterval = 30
        /// How long the app stays awake for what changes in the background.
        static let backgroundDelay: TimeInterval = 5

        private struct State {
            var folders: Set<Container> = []
            var foldersAt: TimeInterval?
            var workingSetAt: TimeInterval?
            var workingSetSentAt: TimeInterval?
            var isInBackground = false
            var backgroundTask: UIBackgroundTaskIdentifier?
            var isAwake: Bool { backgroundTask.map { _ in true } ?? false }
            var backgroundTaskNumber = 0
            /// Something more is about to be written while the app is kept awake.
            var isExpecting = false
        }

        private let state = OSAllocatedUnfairLock(uncheckedState: State())
        private let clock: Clock
        private let tasks: any ShortBackgroundTaskManaging
        /// Finishes what still has to be written before Files can list it.
        private let finishWriting: @Sendable () async -> Void
        private let send: (Container) -> Void

        init(
            clock: Clock = .system,
            tasks: any ShortBackgroundTaskManaging = UIApplicationShortBackgroundTaskManager(),
            finishWriting: @escaping @Sendable () async -> Void = {
                await ConversationManager.finishFileProviderTitles()
                await FilesCopyKeeper.shared.finishNow()
            },
            send: @escaping (Container) -> Void,
        ) {
            self.clock = clock
            self.tasks = tasks
            self.finishWriting = finishWriting
            self.send = send
        }

        /// Something in `folders` changed. None: only something outside of the app's own folders.
        func changed(_ folders: Set<Container>) {
            let now = clock.now()
            let (foldersIn, workingSetIn) = state.withLockUnchecked { s -> (TimeInterval?, TimeInterval?) in
                s.folders.formUnion(folders)
                var foldersIn: TimeInterval?, workingSetIn: TimeInterval?
                if s.foldersAt == nil, !s.folders.isEmpty {
                    foldersIn = Self.folderDelay
                    s.foldersAt = now + Self.folderDelay
                }
                if s.workingSetAt == nil {
                    let at = max(now + Self.folderDelay, (s.workingSetSentAt ?? -.infinity) + Self.workingSetInterval)
                    workingSetIn = at - now
                    s.workingSetAt = at
                }
                return (foldersIn, workingSetIn)
            }
            for delay in Set([foldersIn, workingSetIn].compactMap(\.self)) {
                clock.after(delay) { [weak self] in self?.sendWhatIsDue() }
            }
            if state.withLockUnchecked({ $0.isInBackground && !$0.isAwake }) { stayAwake(for: Self.backgroundDelay) }
        }

        /// What is waiting, and `containers`, now.
        func sendNow(_ containers: [Container] = []) {
            let now = clock.now()
            let isAll = containers.contains(.workingSet)
            let pending = state.withLockUnchecked { s in
                defer {
                    s.folders = []
                    s.foldersAt = nil
                }
                guard s.workingSetAt != nil || isAll else { return s.folders }
                s.workingSetAt = nil
                s.workingSetSentAt = now
                return s.folders.union([.workingSet])
            }
            for container in containers + pending.subtracting(containers).sorted(by: { $0.rawValue < $1.rawValue }) { send(container) }
        }

        private func sendWhatIsDue() {
            // A timer may come a little early.
            let now = clock.now() + 0.05
            let due = state.withLockUnchecked { s -> Set<Container> in
                var due: Set<Container> = []
                if let at = s.foldersAt, at <= now {
                    due = s.folders
                    s.folders = []
                    s.foldersAt = nil
                }
                if let at = s.workingSetAt, at <= now {
                    due.insert(.workingSet)
                    s.workingSetAt = nil
                    s.workingSetSentAt = now
                }
                return due
            }
            for container in due.sorted(by: { $0.rawValue < $1.rawValue }) { send(container) }
        }

        // MARK: The Background

        func didEnterBackground() {
            state.withLockUnchecked { $0.isInBackground = true }
            sendNow()
            stayAwake(for: 0)
        }

        func willEnterForeground() {
            state.withLockUnchecked { $0.isInBackground = false }
        }

        /// Something is about to be written that Files has to hear of. In the background the app stays awake for it.
        func expectChange() {
            let isAwake = state.withLockUnchecked { s -> Bool in
                guard s.isInBackground else { return true }
                s.isExpecting = true
                return s.isAwake
            }
            if !isAwake { stayAwake(for: Self.backgroundDelay) }
        }

        private func stayAwake(for delay: TimeInterval) {
            // Asking for the time waits for the main thread, which may wait for the caller.
            guard Thread.isMainThread else { return DispatchQueue.main.async { [self] in stayAwake(for: delay) } }
            let number = state.withLockUnchecked { s -> Int? in
                guard !s.isAwake else { return nil }
                s.backgroundTask = .invalid
                s.backgroundTaskNumber += 1
                return s.backgroundTaskNumber
            }
            guard let number else { return }
            let task = tasks.beginTask(name: "wiki.qaq.flow.files-signals") { [weak self] in
                self?.sendNow()
                self?.endTask(number)
            }
            state.withLockUnchecked { $0.backgroundTask = task }
            clock.after(delay) { [self] in
                Task.detached(priority: .utility) { [self] in
                    state.withLockUnchecked { $0.isExpecting = false }
                    await finishWriting()
                    sendNow()
                    endTask(number)
                    if state.withLockUnchecked({ $0.isInBackground && ($0.isExpecting || $0.workingSetAt != nil) }) {
                        stayAwake(for: Self.backgroundDelay)
                    }
                }
            }
        }

        private func endTask(_ number: Int) {
            let task = state.withLockUnchecked { s -> UIBackgroundTaskIdentifier? in
                guard s.backgroundTaskNumber == number else { return nil }
                defer { s.backgroundTask = nil }
                return s.backgroundTask
            }
            if let task { tasks.endTask(task) }
        }
    }

#endif
