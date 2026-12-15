import ChatClientKit
@testable import FlowDown
import Foundation
import Testing

struct LocalInferenceQueueTests {
    @Test
    func `concurrent requests run one at a time and in arrival order`() async throws {
        let queue = LocalInferenceQueue(offload: {})
        let stats = ModelTest.Locked((active: 0, maxActive: 0, completed: 0))
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0 ..< 8 {
                group.addTask {
                    try await queue.run {
                        stats.withLock {
                            $0.active += 1
                            $0.maxActive = max($0.maxActive, $0.active)
                        }
                        try await Task.sleep(for: .milliseconds(20))
                        stats.withLock {
                            $0.active -= 1
                            $0.completed += 1
                        }
                    }
                }
            }
            try await group.waitForAll()
        }
        #expect(stats.value.maxActive == 1 && stats.value.completed == 8)
        #expect(await queue.isBusy == false)

        let events = ModelTest.Locked([String]())
        let holder = try await queue.acquire()
        var tasks: [Task<Void, Error>] = []
        for index in 0 ..< 4 {
            tasks.append(Task { try await queue.run { events.append("\(index)") } })
            #expect(await ModelTest.eventually { await queue.waitingCount == index + 1 })
        }
        await queue.release(holder)
        for task in tasks { try await task.value }
        #expect(events.value == ["0", "1", "2", "3"])
    }

    @Test
    func `cancelling waiting, pre-cancelled, and failing requests never block the queue`() async throws {
        let queue = LocalInferenceQueue(offload: {})
        let holder = try await queue.acquire()
        let cancelled = Task { try await queue.acquire() }
        #expect(await ModelTest.eventually { await queue.waitingCount == 1 })
        let next = Task { try await queue.acquire() }
        #expect(await ModelTest.eventually { await queue.waitingCount == 2 })

        cancelled.cancel()
        await #expect(throws: CancellationError.self) { _ = try await cancelled.value }
        #expect(await ModelTest.eventually { await queue.waitingCount == 1 })

        await queue.release(holder)
        let permit = try await next.value
        #expect(await queue.isBusy)
        await queue.release(permit)
        #expect(await queue.isBusy == false)

        let preCancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await queue.acquire()
        }
        await #expect(throws: CancellationError.self) { _ = try await preCancelled.value }
        #expect(await queue.isBusy == false)
        await queue.release(try await queue.acquire())

        await #expect(throws: CancellationError.self) { try await queue.run { throw CancellationError() } }
        #expect(await queue.isBusy == false)
        await queue.release(try await queue.acquire())
    }

    @Test
    func `memory pressure offload runs immediately when idle, defers while busy, and precedes waiting requests`() async throws {
        let idleEvents = ModelTest.Locked([String]())
        let idleQueue = LocalInferenceQueue(offload: { idleEvents.append("offload") })
        await idleQueue.requestOffload()
        #expect(await ModelTest.eventually { idleEvents.value == ["offload"] })
        #expect(await idleQueue.hasPendingOffload == false)

        let busyEvents = ModelTest.Locked([String]())
        let busyQueue = LocalInferenceQueue(offload: { busyEvents.append("offload") })
        let generation = try await busyQueue.acquire()
        await busyQueue.requestOffload()
        try await Task.sleep(for: .milliseconds(100))
        #expect(busyEvents.value.isEmpty)
        #expect(await busyQueue.hasPendingOffload)
        busyEvents.append("generation finished")
        await busyQueue.release(generation)
        #expect(await ModelTest.eventually { busyEvents.value.count == 2 })
        #expect(busyEvents.value == ["generation finished", "offload"])
        #expect(await ModelTest.eventually { await busyQueue.isBusy == false })

        let deferredEvents = ModelTest.Locked([String]())
        let deferredQueue = LocalInferenceQueue(offload: {
            try? await Task.sleep(for: .milliseconds(50))
            deferredEvents.append("offload")
        })
        let first = try await deferredQueue.acquire()
        let second = Task { try await deferredQueue.run { deferredEvents.append("second") } }
        #expect(await ModelTest.eventually { await deferredQueue.waitingCount == 1 })
        await deferredQueue.requestOffload()
        await deferredQueue.release(first)
        try await second.value
        #expect(deferredEvents.value == ["offload", "second"])

        let activeEvents = ModelTest.Locked([String]())
        let gate = ModelTest.AsyncGate()
        let activeQueue = LocalInferenceQueue(offload: {
            await gate.wait()
            activeEvents.append("offload")
        })
        await activeQueue.requestOffload()
        let request = Task { try await activeQueue.run { activeEvents.append("request") } }
        #expect(await ModelTest.eventually { await activeQueue.waitingCount == 1 })
        #expect(activeEvents.value.isEmpty)
        await gate.open()
        try await request.value
        #expect(activeEvents.value == ["offload", "request"])
    }
}

@Suite(.serialized, .globalAppState)
struct ModelManagerOnDeviceQueueTests {
    @Test
    func `concurrent on-device streams are serialized`() async throws {
        try await ModelTest.withIsolatedManager(isolatedQueue: true, onDevice: true) { manager, _ in
            let stats = ModelTest.Locked((active: 0, maxActive: 0, completed: 0))
            let service = ChatServiceSpy(streamHandler: { _ in
                stats.withLock {
                    $0.active += 1
                    $0.maxActive = max($0.maxActive, $0.active)
                }
                return AnyAsyncSequence(AsyncThrowingStream<ChatResponseChunk, Error> { continuation in
                    let task = Task {
                        continuation.yield(.text("Hello"))
                        try? await Task.sleep(for: .milliseconds(80))
                        stats.withLock {
                            $0.active -= 1
                            $0.completed += 1
                        }
                        continuation.finish()
                    }
                    continuation.onTermination = { _ in task.cancel() }
                })
            })
            manager.chatServiceFactory = { _, _ in service }
            try await withThrowingTaskGroup(of: String.self) { group in
                for _ in 0 ..< 3 {
                    group.addTask { try await ModelTest.collectText(from: try await manager.streamingInfer(with: "on-device-model", input: ModelTest.ping)) }
                }
                for try await text in group { #expect(text == "Hello") }
            }
            #expect(stats.value.maxActive == 1 && stats.value.completed == 3)
        }
    }

    @Test
    func `cancelling stream frees queue and memory pressure during stream waits until end`() async throws {
        try await ModelTest.withIsolatedManager(isolatedQueue: true, onDevice: true) { manager, _ in
            let endless = ModelTest.streamSpy { $0.yield(.text("Still going")) }
            let finite = ChatServiceSpy(streamHandler: { _ in AnyAsyncSequence(makeResponseStream([.text("Done")])) })
            manager.chatServiceFactory = { id, _ in id == "endless" ? endless : finite }

            let first = try await manager.streamingInfer(with: "endless", input: ModelTest.ping)
            let received = ModelTest.Locked(false)
            let consumer = Task { for try await _ in first { received.withLock { $0 = true } } }
            #expect(await ModelTest.eventually { received.value })
            #expect(await manager.localInferenceQueue.isBusy)
            consumer.cancel()

            let second = Task { try await ModelTest.collectText(from: try await manager.streamingInfer(with: "finite", input: ModelTest.ping)) }
            let secondText = try await ModelTest.withTimeout(.seconds(10)) { try await second.value }
            #expect(secondText == "Done")
            #expect(await ModelTest.eventually { await manager.localInferenceQueue.isBusy == false })
        }

        try await ModelTest.withIsolatedManager(isolatedQueue: true, onDevice: true) { manager, _ in
            let events = ModelTest.Locked([String]())
            manager.localInferenceQueue = LocalInferenceQueue(offload: { events.append("offload") })
            let finishGeneration = ModelTest.AsyncGate()
            manager.chatServiceFactory = { _, _ in
                ModelTest.streamSpy { continuation in
                    let task = Task {
                        continuation.yield(.text("Hello"))
                        await finishGeneration.wait()
                        events.append("generation finished")
                        continuation.finish()
                    }
                    continuation.onTermination = { _ in task.cancel() }
                }
            }
            let stream = try await manager.streamingInfer(with: "on-device-model", input: ModelTest.ping)
            let consumer = Task { for try await _ in stream {} }
            #expect(await ModelTest.eventually { await manager.localInferenceQueue.isBusy })
            await manager.localInferenceQueue.requestOffload()
            try await Task.sleep(for: .milliseconds(100))
            #expect(events.value.isEmpty)
            await finishGeneration.open()
            try await consumer.value
            #expect(await ModelTest.eventually { events.value.count == 2 })
            #expect(events.value == ["generation finished", "offload"])
        }
    }

    @Test
    func `remote models bypass the on-device queue while buffered on-device requests wait`() async throws {
        try await ModelTest.withIsolatedManager(isolatedQueue: true) { manager, _ in
            let remote = ChatServiceSpy(chatHandler: { _ in ChatResponse(reasoning: "", text: "Remote", images: [], tools: []) })
            manager.chatServiceFactory = { _, _ in remote }
            let holder = try await manager.localInferenceQueue.acquire()
            let remoteResponse = try await ModelTest.withTimeout(.seconds(10)) { try await manager.infer(with: "remote-model", input: ModelTest.ping) }
            #expect(remoteResponse.text == "Remote")
            await manager.localInferenceQueue.release(holder)
        }
        try await ModelTest.withIsolatedManager(isolatedQueue: true, onDevice: true) { manager, _ in
            let local = ChatServiceSpy(chatHandler: { _ in ChatResponse(reasoning: "", text: "Local", images: [], tools: []) })
            manager.chatServiceFactory = { _, _ in local }
            let holder = try await manager.localInferenceQueue.acquire()
            let request = Task { try await manager.infer(with: "on-device-model", input: ModelTest.ping) }
            #expect(await ModelTest.eventually { await manager.localInferenceQueue.waitingCount == 1 })
            #expect(local.receivedBodies.isEmpty)
            await manager.localInferenceQueue.release(holder)
            let localResponse = try await request.value
            #expect(localResponse.text == "Local")
            #expect(await manager.localInferenceQueue.isBusy == false)
        }
    }
}
