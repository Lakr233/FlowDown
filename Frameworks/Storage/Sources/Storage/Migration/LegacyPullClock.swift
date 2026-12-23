import Foundation
import os

/// The time a pull measures its timeouts with. It stands still while the app is in the background, where the system may
/// suspend it at any moment, and while the device sleeps: nothing can arrive then.
public final class LegacyPullClock: Sendable {
    public static let shared = LegacyPullClock()

    private struct State {
        var pausedAt: Date?
        var paused: TimeInterval = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let date: @Sendable () -> Date

    /// Only differences count, so that by default it is the time since the device started, which leaves out its sleep.
    public init(date: @escaping @Sendable () -> Date = { Date(timeIntervalSinceReferenceDate: ProcessInfo.processInfo.systemUptime) }) {
        self.date = date
    }

    public var now: Date {
        state.withLock { ($0.pausedAt ?? date()) - $0.paused }
    }

    public func pause() {
        state.withLock { s in
            if s.pausedAt == nil { s.pausedAt = date() }
        }
    }

    public func resume() {
        state.withLock { s in
            guard let pausedAt = s.pausedAt else { return }
            s.paused += max(0, date().timeIntervalSince(pausedAt))
            s.pausedAt = nil
        }
    }
}
