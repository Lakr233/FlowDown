import Foundation
import os

/// How many records one legacy pull has read: those saved so far, plus the ones of the batch that is being received. The
/// number never goes back, also when a batch is received again or a zone is read from its beginning.
final class LegacyPullCounter: Sendable {
    private struct State {
        var saved = 0
        var received = 0
        var reported = 0
        var lastReport: DispatchTime?
        var isReportScheduled = false
        var isOver = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let interval: TimeInterval
    private let report: @Sendable (Int) -> Void

    /// Calls `report` at most once per `interval`, and always with the latest number in the end.
    init(interval: TimeInterval = 0.2, report: @escaping @Sendable (Int) -> Void = { _ in }) {
        self.interval = interval
        self.report = report
    }

    /// A batch is about to be received, with `saved` records on disk.
    func batchBegins(saved: Int) {
        update { s in
            s.saved = saved
            s.received = 0
        }
    }

    /// One more record of that batch is here.
    func recordArrived() {
        update { $0.received += 1 }
    }

    /// Nothing is read any more. Nothing is reported after this returns.
    func end(saved: Int) {
        state.withLock { s in
            s.saved = saved
            s.received = 0
            reportLocked(&s)
            s.isOver = true
        }
    }

    private func update(_ change: @Sendable (inout State) -> Void) {
        state.withLock { s in
            guard !s.isOver else { return }
            change(&s)
            guard !s.isReportScheduled else { return }
            guard let due = s.lastReport.map({ $0 + interval }), due > .now() else { return reportLocked(&s) }
            s.isReportScheduled = true
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: due) { [self] in
                state.withLock { s in
                    s.isReportScheduled = false
                    if !s.isOver { reportLocked(&s) }
                }
            }
        }
    }

    /// Inside the lock, so that the numbers arrive in order.
    private func reportLocked(_ s: inout State) {
        let count = s.saved + s.received
        guard count > s.reported else { return }
        s.reported = count
        s.lastReport = .now()
        report(count)
    }
}
