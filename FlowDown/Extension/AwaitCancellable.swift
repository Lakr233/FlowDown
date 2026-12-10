import Foundation
import os

enum AwaitCancellableError: Error, LocalizedError {
    case timedOut
    var errorDescription: String? { String(localized: "Operation timed out.") }
}

func awaitCancellable<T: Sendable>(
    timeout: Duration? = nil,
    _ operation: @escaping @Sendable () async throws -> T,
    onAbandon: (@Sendable () -> Void)? = nil,
) async throws -> T {
    if Task.isCancelled {
        onAbandon?()
        throw CancellationError()
    }
    let waiter = CancellableWaiter<T>()
    let timeoutTask = timeout.map { duration in
        Task {
            try? await Task.sleep(for: duration)
            if !Task.isCancelled { waiter.abandon(throwing: AwaitCancellableError.timedOut) }
        }
    }
    Task {
        defer { timeoutTask?.cancel() }
        do { waiter.complete(with: .success(try await operation())) }
        catch { waiter.complete(with: .failure(error)) }
    }
    return try await waiter.value(onAbandon: onAbandon)
}

final class CancellableWaiter<T: Sendable>: @unchecked Sendable {
    private enum State {
        case idle, finished
        case pendingResult(Result<T, Error>)
        case waiting(CheckedContinuation<T, Error>, onAbandon: (@Sendable () -> Void)?)
        case abandonedBeforeWait(Error)
    }

    private let state = OSAllocatedUnfairLock(initialState: State.idle)

    func value(onAbandon: (@Sendable () -> Void)? = nil) async throws -> T {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
                let settled: (Result<T, Error>, Bool)? = state.withLock { current in
                    switch current {
                    case .idle:
                        current = .waiting(continuation, onAbandon: onAbandon)
                        return nil
                    case let .pendingResult(result):
                        current = .finished
                        return (result, false)
                    case let .abandonedBeforeWait(error):
                        current = .finished
                        return (.failure(error), true)
                    case .waiting, .finished:
                        assertionFailure("CancellableWaiter awaited twice")
                        return (.failure(CancellationError()), true)
                    }
                }
                if let (result, abandoned) = settled {
                    if abandoned { onAbandon?() }
                    continuation.resume(with: result)
                }
            }
        } onCancel: { abandon(throwing: CancellationError()) }
    }

    @discardableResult
    func complete(with result: Result<T, Error>) -> Bool {
        let (continuation, accepted): (CheckedContinuation<T, Error>?, Bool) = state.withLock { current in
            switch current {
            case .idle:
                current = .pendingResult(result)
                return (nil, true)
            case let .waiting(continuation, _):
                current = .finished
                return (continuation, true)
            case .pendingResult, .abandonedBeforeWait, .finished: return (nil, false)
            }
        }
        continuation?.resume(with: result)
        return accepted
    }

    func abandon(throwing error: Error) {
        let waiting: (CheckedContinuation<T, Error>, (@Sendable () -> Void)?)? = state.withLock { current in
            switch current {
            case .idle, .pendingResult:
                current = .abandonedBeforeWait(error)
                return nil
            case let .waiting(continuation, onAbandon):
                current = .finished
                return (continuation, onAbandon)
            case .abandonedBeforeWait, .finished: return nil
            }
        }
        guard let (continuation, onAbandon) = waiting else { return }
        onAbandon?()
        continuation.resume(throwing: error)
    }
}
