import Foundation
import os
#if !APP_EXTENSION
    import UIKit
#endif

/// A result that comes once: what comes after the first one is ignored. Cancelling who waits for it ends the wait.
final class OneShotResult<Value: Sendable>: Sendable {
    private struct State {
        var result: Result<Value, any Error>?
        var waiter: CheckedContinuation<Value, any Error>?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func finish(_ result: Result<Value, any Error>) {
        let waiter: CheckedContinuation<Value, any Error>? = state.withLock {
            guard $0.result == nil else { return nil }
            $0.result = result
            let waiter = $0.waiter
            $0.waiter = nil
            return waiter
        }
        waiter?.resume(with: result)
    }

    /// For one waiter.
    func value() async throws -> Value {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let result: Result<Value, any Error>? = state.withLock {
                    if $0.result == nil { $0.waiter = continuation }
                    return $0.result
                }
                if let result { continuation.resume(with: result) }
            }
        } onCancel: { finish(.failure(CancellationError())) }
    }
}

extension Task where Failure == any Error {
    /// `value` for somebody who only shares this task: cancelling the wait leaves the task running.
    var sharedValue: Success {
        get async throws {
            let shared = OneShotResult<Success>()
            Task<Void, Never> { shared.finish(await result) }
            return try await shared.value()
        }
    }
}

/// Cancels `work` when it takes longer than `limit` and waits until it has ended. What it finished in that last moment counts.
func withTimeLimit<Value: Sendable>(
    _ limit: Duration, orThrow timeIsUp: any Error, _ work: @escaping @Sendable () async throws -> Value,
) async throws -> Value {
    let task = Task { try await work() }
    let isTimeUp = OSAllocatedUnfairLock(initialState: false)
    let clock = Task {
        try await Task.sleep(for: limit)
        isTimeUp.withLock { $0 = true }
        task.cancel()
    }
    defer { clock.cancel() }
    do {
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    } catch {
        throw isTimeUp.withLock { $0 } ? timeIsUp : error
    }
}

/// Keeps the app running until `work` is done when the person leaves it in the middle. The provider takes a refresh
/// token once: an answer that is never read costs the sign-in.
func withBackgroundTime<Value: Sendable>(_ work: @Sendable () async throws -> Value) async rethrows -> Value {
    #if APP_EXTENSION
        return try await work()
    #else
        let time = await BackgroundTime()
        do {
            let value = try await work()
            await time.end()
            return value
        } catch {
            await time.end()
            throw error
        }
    #endif
}

#if !APP_EXTENSION
    @MainActor
    private final class BackgroundTime {
        private var id = UIBackgroundTaskIdentifier.invalid

        init() {
            id = UIApplication.shared.beginBackgroundTask(withName: "wiki.qaq.flowdown.subscription") { [weak self] in
                MainActor.assumeIsolated { self?.end() }
            }
        }

        func end() {
            guard id != .invalid else { return }
            UIApplication.shared.endBackgroundTask(id)
            id = .invalid
        }
    }
#endif
