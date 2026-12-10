@testable import FlowDown
import Foundation
import os
import Testing

struct AwaitCancellableTests {
    private func captureError(_ body: @escaping @Sendable () async throws -> Int) -> Task<Error?, Never> {
        Task {
            do {
                _ = try await body()
                return nil
            } catch {
                return error
            }
        }
    }

    @Test
    func `normal completion returns the value without abandoning`() async throws {
        let abandonCount = OSAllocatedUnfairLock(initialState: 0)
        let value = try await awaitCancellable { 42 } onAbandon: { abandonCount.withLock { $0 += 1 } }
        #expect(value == 42 && abandonCount.withLock { $0 } == 0)
    }

    @Test
    func `cancellation mid-wait and pre-cancelled tasks throw and abandon once`() async throws {
        let midAbandon = OSAllocatedUnfairLock(initialState: 0)
        let midTask = captureError {
            try await awaitCancellable {
                try await Task.sleep(for: .seconds(60))
                return 1
            } onAbandon: { midAbandon.withLock { $0 += 1 } }
        }
        try await Task.sleep(for: .milliseconds(100))
        let start = ContinuousClock.now
        midTask.cancel()
        let midError = await midTask.value
        #expect(ContinuousClock.now - start < .seconds(5) && midError is CancellationError && midAbandon.withLock { $0 } == 1)

        let preAbandon = OSAllocatedUnfairLock(initialState: 0)
        let operationRan = OSAllocatedUnfairLock(initialState: false)
        let preTask = captureError {
            while !Task.isCancelled { await Task.yield() }
            return try await awaitCancellable {
                operationRan.withLock { $0 = true }
                return 1
            } onAbandon: { preAbandon.withLock { $0 += 1 } }
        }
        preTask.cancel()
        let preError = await preTask.value
        #expect(preError is CancellationError && preAbandon.withLock { $0 } == 1 && !operationRan.withLock { $0 })
    }

    @Test
    func `timeout abandons the wait with timedOut`() async {
        let abandonCount = OSAllocatedUnfairLock(initialState: 0)
        let start = ContinuousClock.now
        await #expect(throws: AwaitCancellableError.self) {
            _ = try await awaitCancellable(timeout: .milliseconds(100)) {
                try await Task.sleep(for: .seconds(60))
                return 1
            } onAbandon: { abandonCount.withLock { $0 += 1 } }
        }
        #expect(ContinuousClock.now - start < .seconds(10) && abandonCount.withLock { $0 } == 1)
    }

    @Test
    func `waiter handles pre-arrival late result and racing complete versus abandon`() async throws {
        let early = CancellableWaiter<Int>()
        #expect(early.complete(with: .success(9)))
        let delivered = try await early.value()
        #expect(delivered == 9)

        let late = CancellableWaiter<Int>()
        let task = Task { try await late.value() }
        try await Task.sleep(for: .milliseconds(50))
        late.abandon(throwing: CancellationError())
        #expect(!late.complete(with: .success(7)))
        await #expect(throws: CancellationError.self) { _ = try await task.value }

        for _ in 0 ..< 200 {
            let waiter = CancellableWaiter<Int>()
            let awaiting = Task { try? await waiter.value() }
            let completer = Task { waiter.complete(with: .success(1)) }
            let abandoner = Task { waiter.abandon(throwing: CancellationError()) }
            _ = await (completer.value, abandoner.value, awaiting.value)
        }
    }
}
