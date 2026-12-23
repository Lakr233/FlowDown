import Foundation
import os

/// Ends coordinated accesses that wait for a file somebody else holds, from another thread: they throw `CancellationError`,
/// and so does every one started afterwards. One whose turn has come runs to its end.
public final class CoordinationCanceller: Sendable {
    /// Of the work on this thread, for `DataAreaFiles`.
    struct Scope: Sendable {
        let canceller: CoordinationCanceller
        let mayWrite: @Sendable () throws -> Void
    }

    @TaskLocal static var scope: Scope?

    private struct State {
        var isCancelled = false
        var coordinators: [NSFileCoordinator] = []
    }

    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    public init() {}

    public var isCancelled: Bool { state.withLockUnchecked { $0.isCancelled } }

    public func cancel() {
        let coordinators = state.withLockUnchecked { s in
            s.isCancelled = true
            return s.coordinators
        }
        coordinators.forEach { $0.cancel() }
    }

    /// Every coordinated access `work` makes can be ended by `cancel()`. `mayWrite` is asked once a coordinated write has its
    /// turn, however long it waited, and before it changes anything.
    public func run<Value>(mayWrite: @escaping @Sendable () throws -> Void, _ work: () throws -> Value) rethrows -> Value {
        try Self.$scope.withValue(Scope(canceller: self, mayWrite: mayWrite), operation: work)
    }

    func begin(_ coordinator: NSFileCoordinator) throws {
        try state.withLockUnchecked { s in
            guard !s.isCancelled else { throw CancellationError() }
            s.coordinators.append(coordinator)
        }
    }

    func end(_ coordinator: NSFileCoordinator) {
        state.withLockUnchecked { $0.coordinators.removeAll { $0 === coordinator } }
    }
}
