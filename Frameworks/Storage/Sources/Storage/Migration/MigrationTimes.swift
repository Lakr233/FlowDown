import Foundation
import os

/// How long each step of moving the old conversations took, added up for the log a person can share: a phone needs ten times as
/// long for one as a simulator, and only its log can say where. Numbers only, nothing of the conversations.
final class MigrationTimes: Sendable {
    enum Step: String, CaseIterable {
        /// The rows of the old database; waiting while somebody else reads it.
        case read, lock
        /// `queue`: until the conversation's own queue takes it. `files`: until file coordination lets it go on.
        case convert, queue, files, write, check
        /// `migration.json`.
        case save
        /// On a queue of its own, besides all others. At the end the last ones may still be on it, and are not counted.
        case index
        case pause
    }

    private struct Sums {
        var steps: [Step: Duration] = [:]
        var all: Duration = .zero
        var conversations = 0
        var skipped = 0
    }

    private struct State {
        var latest = Sums()
        var total = Sums()
        var countedUntil = ContinuousClock.now
    }

    /// Of the conversation that is moved here. One that is moved because somebody opens it has none.
    @TaskLocal static var current: MigrationTimes?
    /// What the running step waited for: it does not count as its own time.
    @TaskLocal private static var waited: OSAllocatedUnfairLock<Duration>?

    private static let conversationsInALine = 20

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let pass: String
    private let log: @Sendable (String) -> Void

    /// - Parameter isAfterPull: with the records of the old iCloud, not only the old database of this device.
    init(isAfterPull: Bool, log: @escaping @Sendable (String) -> Void = { Logger.database.infoFile($0) }) {
        pass = isAfterPull ? "icloud" : "device"
        self.log = log
    }

    /// Runs `work` as `step` of what `times` adds up.
    static func time<T>(_ step: Step, in times: MigrationTimes? = MigrationTimes.current, _ work: () throws -> T) rethrows -> T {
        guard let times else { return try work() }
        let waited = OSAllocatedUnfairLock(initialState: Duration.zero)
        let start = ContinuousClock.now
        defer { times.add(step, start.duration(to: .now) - waited.withLock { $0 }) }
        return try $waited.withValue(waited, operation: work)
    }

    /// Before something is waited for; the result is called when it is there.
    static func wait(for step: Step) -> (@Sendable () -> Void)? {
        guard let current else { return nil }
        let waited = waited
        let start = ContinuousClock.now
        return {
            let time = start.duration(to: .now)
            current.add(step, time)
            waited?.withLock { $0 += time }
        }
    }

    func add(_ step: Step, _ time: Duration) {
        state.withLock { $0.latest.steps[step, default: .zero] += time }
    }

    /// `isSkipped`: there was nothing to move, or not yet.
    func conversationEnded(isSkipped: Bool) {
        let line = state.withLock { state -> String? in
            Self.countTime(&state)
            if isSkipped { state.latest.skipped += 1 } else { state.latest.conversations += 1 }
            guard state.latest.conversations == Self.conversationsInALine else { return nil }
            defer { Self.close(&state) }
            return Self.text(state.latest)
        }
        if let line { log("[Migration] times pass=\(pass) \(line)") }
    }

    /// The whole pass, however it ended.
    func ended() {
        let total = state.withLock { state in
            // A pause, or one that was stopped in the middle, came after the last one that ended.
            Self.countTime(&state)
            Self.close(&state)
            return state.total
        }
        guard total.conversations + total.skipped > 0 else { return }
        log("[Migration] times pass=\(pass) end \(Self.text(total))")
    }

    private static func countTime(_ state: inout State) {
        let now = ContinuousClock.now
        state.latest.all += state.countedUntil.duration(to: now)
        state.countedUntil = now
    }

    private static func close(_ state: inout State) {
        state.total.steps.merge(state.latest.steps, uniquingKeysWith: +)
        state.total.all += state.latest.all
        state.total.conversations += state.latest.conversations
        state.total.skipped += state.latest.skipped
        state.latest = Sums()
    }

    private static func text(_ sums: Sums) -> String {
        let steps = Step.allCases.map { "\($0.rawValue)=\(milliseconds(sums.steps[$0] ?? .zero))" }
        return "conversations=\(sums.conversations) skipped=\(sums.skipped) ms=\(milliseconds(sums.all)) \(steps.joined(separator: " "))"
    }

    private static func milliseconds(_ time: Duration) -> Int { Int((time / .milliseconds(1)).rounded()) }
}
