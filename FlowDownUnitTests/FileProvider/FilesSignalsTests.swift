#if !targetEnvironment(macCatalyst)

    import FileProvider
    @testable import FlowDown
    import Foundation
    import os
    import Testing
    import UIKit

    @MainActor
    struct FilesSignalsTests {
        /// A clock that only moves when it is told to.
        final class Time {
            var now: TimeInterval = 1000
            var waiting: [(at: TimeInterval, run: () -> Void)] = []

            func pass(_ seconds: TimeInterval) {
                let end = now + seconds
                while let index = waiting.indices.filter({ waiting[$0].at <= end }).min(by: { waiting[$0].at < waiting[$1].at }) {
                    let next = waiting.remove(at: index)
                    now = max(now, next.at)
                    next.run()
                }
                now = end
            }
        }

        final class Tasks: ShortBackgroundTaskManaging, @unchecked Sendable {
            let state = OSAllocatedUnfairLock(uncheckedState: (begun: 0, ended: 0, expire: (@Sendable () -> Void)?.none))
            func beginTask(name _: String, expirationHandler: @escaping @Sendable () -> Void) -> UIBackgroundTaskIdentifier {
                state.withLockUnchecked {
                    $0.begun += 1
                    $0.expire = expirationHandler
                    return UIBackgroundTaskIdentifier(rawValue: $0.begun)
                }
            }

            func endTask(_: UIBackgroundTaskIdentifier) { state.withLockUnchecked { $0.ended += 1 } }
            var open: Int { state.withLockUnchecked { $0.begun - $0.ended } }
        }

        final class Sent: @unchecked Sendable {
            private let list = OSAllocatedUnfairLock<[String]>(initialState: [])
            func add(_ container: NSFileProviderItemIdentifier) { list.withLock { $0.append(container.rawValue) } }
            func count(_ container: NSFileProviderItemIdentifier) -> Int { list.withLock { $0.count { $0 == container.rawValue } } }
            func take() -> Set<String> {
                list.withLock { all in
                    defer { all = [] }
                    return Set(all)
                }
            }
        }

        static let day = NSFileProviderItemIdentifier("convdir:2026-12/2026-12-23")
        let time = Time(), tasks = Tasks(), sent = Sent()

        func make(finishWriting: @escaping @Sendable () async -> Void = {}) -> FilesSignals {
            let time = time, sent = sent
            return FilesSignals(
                clock: .init(now: { time.now }, after: { time.waiting.append((time.now + $0, $1)) }),
                tasks: tasks, finishWriting: finishWriting, send: { sent.add($0) },
            )
        }

        func until(_ condition: () -> Bool) async throws {
            for _ in 0 ..< 500 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
            #expect(condition())
        }

        @Test
        func `a minute of chatting signals its folder soon and the working set twice, and the last change is told`() {
            let signals = make()
            for _ in 0 ..< 20 {
                // The titles, then the copy.
                signals.changed([Self.day])
                time.pass(0.5)
                signals.changed([Self.day])
                time.pass(2.5)
            }
            #expect(sent.count(Self.day) == 20)
            #expect(sent.count(.workingSet) == 2)
            // Changes after the last signal of the working set are still told.
            time.pass(30)
            #expect(sent.count(.workingSet) == 3)
            #expect(sent.count(.rootContainer) == 0)
            _ = sent.take()
            time.pass(300)
            #expect(sent.take().isEmpty)
        }

        @Test
        func `what is waiting is told at once with everything else`() {
            let signals = make()
            signals.changed([Self.day])
            signals.sendNow(SharedFilesDomain.mappedContainerIdentifiers)
            #expect(sent.take() == Set(SharedFilesDomain.mappedContainerIdentifiers.map(\.rawValue)).union([Self.day.rawValue]))
            time.pass(60)
            #expect(sent.take().isEmpty)
        }

        @Test
        func `the last change is told at once when the app goes to the background`() async throws {
            let sent = sent, signalsBox = OSAllocatedUnfairLock<FilesSignals?>(uncheckedState: nil)
            // The copy of the last message is only made now.
            let signals = make { signalsBox.withLockUnchecked { $0 }?.changed(["convdir:late"].reduce(into: []) { $0.insert(.init($1)) }) }
            signalsBox.withLockUnchecked { $0 = signals }
            signals.changed([Self.day])
            time.pass(2)
            _ = sent.take()

            signals.changed([Self.day])
            signals.didEnterBackground()
            // Without waiting for anything.
            #expect(sent.take() == [Self.day.rawValue, NSFileProviderItemIdentifier.workingSet.rawValue])
            #expect(tasks.open == 1)
            time.pass(0)
            try await until { tasks.open == 0 }
            #expect(sent.take() == ["convdir:late", NSFileProviderItemIdentifier.workingSet.rawValue])
        }

        @Test
        func `a change in the background keeps the app awake until it is told`() async throws {
            let signals = make()
            signals.didEnterBackground()
            time.pass(0)
            try await until { tasks.open == 0 }
            _ = sent.take()

            signals.expectChange()
            #expect(tasks.open == 1)
            signals.changed([Self.day])
            time.pass(FilesSignals.backgroundDelay)
            try await until { tasks.open == 0 }
            #expect(sent.take() == [Self.day.rawValue, NSFileProviderItemIdentifier.workingSet.rawValue])

            // The system takes the time back.
            signals.changed([Self.day])
            tasks.state.withLockUnchecked { $0.expire }?()
            #expect(tasks.open == 0)
            #expect(sent.take() == [Self.day.rawValue, NSFileProviderItemIdentifier.workingSet.rawValue])

            signals.willEnterForeground()
            signals.changed([Self.day])
            #expect(tasks.open == 0)
        }

        @Test
        func `a changed conversation names its folder and those around it`() {
            #expect(SharedFilesDomain.conversationContainers(of: ["2026-12/2026-12-23/a.fdconv", "b.fdconv"]) == [
                .init("__fd_conversations__"), .init("convdir:2026-12"), .init("convdir:2026-12/2026-12-23"),
            ])
        }

        @Test
        func `the folder that shows what is in a changed conversation is told unless many change at once`() {
            #expect(SharedFilesDomain.conversationContents(of: ["2026-12/2026-12-23/a.fdconv", "b.fdconv"]) == [
                .init("convfold:2026-12/2026-12-23/a.fdconv"), .init("convfold:b.fdconv"),
            ])
            #expect(SharedFilesDomain.conversationContents(of: (0 ... 50).map { "\($0).fdconv" }).isEmpty)
        }
    }

#endif
