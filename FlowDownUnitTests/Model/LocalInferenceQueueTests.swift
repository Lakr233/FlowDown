import ChatClientKit
@testable import FlowDown
import Foundation
import KWWKAI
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

    /// Models an upstream MLX stream whose consumer cancellation must wait for the in-flight Metal
    /// generation task to finish draining before the stream ends.
    private struct DrainingMockSequence: AsyncSequence, Sendable {
        typealias Element = ChatResponseChunk

        let firstChunk: String
        let onCancelled: @Sendable () async -> Void
        let drainGate: ModelTest.AsyncGate
        let onDrained: @Sendable () async -> Void

        struct AsyncIterator: AsyncIteratorProtocol {
            let firstChunk: String
            let onCancelled: @Sendable () async -> Void
            let drainGate: ModelTest.AsyncGate
            let onDrained: @Sendable () async -> Void
            var yieldedFirst = false
            var finished = false

            mutating func next() async throws -> ChatResponseChunk? {
                guard !finished else { return nil }
                if !yieldedFirst {
                    yieldedFirst = true
                    if !Task.isCancelled {
                        return .text(firstChunk)
                    }
                }
                let cancelledGate = ModelTest.AsyncGate()
                await withTaskCancellationHandler {
                    await cancelledGate.wait()
                } onCancel: {
                    Task { await cancelledGate.open() }
                }
                await onCancelled()
                await drainGate.wait()
                await onDrained()
                finished = true
                return nil
            }
        }

        func makeAsyncIterator() -> AsyncIterator {
            AsyncIterator(firstChunk: firstChunk, onCancelled: onCancelled, drainGate: drainGate, onDrained: onDrained)
        }
    }

    @Test
    func `cancelling streamingInfer holds LocalInferenceQueue until upstream finishes draining before offload or next request`() async throws {
        try await ModelTest.withIsolatedManager(isolatedQueue: true, onDevice: true) { manager, _ in
            let events = ModelTest.Locked([String]())
            manager.localInferenceQueue = LocalInferenceQueue(offload: { events.append("offload") })

            let upstreamCancelled = ModelTest.AsyncGate()
            let drainGate = ModelTest.AsyncGate()
            let firstReceived = ModelTest.AsyncGate()

            let firstService = ChatServiceSpy(streamHandler: { _ in
                AnyAsyncSequence(DrainingMockSequence(
                    firstChunk: "Partial",
                    onCancelled: {
                        events.append("first-cancelled")
                        await upstreamCancelled.open()
                    },
                    drainGate: drainGate,
                    onDrained: { events.append("first-drained") },
                ))
            })
            let secondService = ChatServiceSpy(streamHandler: { _ in
                events.append("second-started")
                return AnyAsyncSequence(makeResponseStream([.text("Second")]))
            })
            manager.chatServiceFactory = { id, _ in id == "first" ? firstService : secondService }

            let firstStream = try await manager.streamingInfer(with: "first", input: ModelTest.ping, throttleForUI: false)
            let firstConsumer = Task {
                for try await _ in firstStream {
                    await firstReceived.open()
                }
            }
            await firstReceived.wait()
            #expect(await manager.localInferenceQueue.isBusy)

            await manager.localInferenceQueue.requestOffload()
            let secondTask = Task {
                try await ModelTest.collectText(from: try await manager.streamingInfer(with: "second", input: ModelTest.ping, throttleForUI: false))
            }
            #expect(await ModelTest.eventually { await manager.localInferenceQueue.waitingCount == 1 })

            firstConsumer.cancel()
            await upstreamCancelled.wait()

            // While the cancelled MLX stream is still draining, LocalInferenceQueue MUST stay held:
            // neither GPU offload nor the queued second inference may begin.
            try await Task.sleep(for: .milliseconds(80))
            #expect(await manager.localInferenceQueue.isBusy)
            #expect(events.value == ["first-cancelled"])

            await drainGate.open()
            let secondText = try await ModelTest.withTimeout(.seconds(10)) { try await secondTask.value }
            #expect(secondText == "Second")
            #expect(events.value == ["first-cancelled", "first-drained", "offload", "second-started"])
            #expect(await ModelTest.eventually { await manager.localInferenceQueue.isBusy == false })
        }
    }

    @Test
    func `cancelling ChatServiceBridgeProvider waits for on-device drain before settling aborted`() async throws {
        try await ModelTest.withIsolatedManager(isolatedQueue: true, onDevice: true) { manager, _ in
            let events = ModelTest.Locked([String]())
            let upstreamCancelled = ModelTest.AsyncGate()
            let drainGate = ModelTest.AsyncGate()
            let bridgeSettled = ModelTest.Locked(false)

            manager.chatServiceFactory = { _, _ in
                ChatServiceSpy(streamHandler: { _ in
                    AnyAsyncSequence(DrainingMockSequence(
                        firstChunk: "Partial",
                        onCancelled: {
                            events.append("upstream-cancelled")
                            await upstreamCancelled.open()
                        },
                        drainGate: drainGate,
                        onDrained: { events.append("upstream-drained") },
                    ))
                })
            }

            let provider = ChatServiceBridgeProvider(scope: .mlx, manager: manager)
            let model = ChatServiceBridgeProvider.model(identifier: "local-mlx", scope: .mlx, capabilities: [], contextWindow: 8192)
            let context = KWWKAI.Context(systemPrompt: "You are FlowDown.", messages: [.user(KWWKAI.UserMessage(text: "Ping"))])
            let handle = CancellationHandle()
            let stream = provider.stream(model: model, context: context, options: StreamOptions(cancellation: handle))

            let consumer = Task {
                for await event in stream {
                    if event.type == "text_delta" {
                        handle.cancel(reason: "user")
                    }
                }
                let result = await stream.result()
                events.append("bridge-settled")
                bridgeSettled.withLock { $0 = true }
                return result
            }

            await upstreamCancelled.wait()
            try await Task.sleep(for: .milliseconds(80))
            #expect(bridgeSettled.value == false)
            #expect(await manager.localInferenceQueue.isBusy)

            await drainGate.open()
            let message = try await ModelTest.withTimeout(.seconds(10)) { await consumer.value }
            #expect(message.stopReason == .aborted)
            #expect(await manager.localInferenceQueue.isBusy == false)
            #expect(events.value == ["upstream-cancelled", "upstream-drained", "bridge-settled"])
        }
    }

    @Test
    func `cancelling non-streaming infer holds LocalInferenceQueue until upstream finishes cleanup`() async throws {
        try await ModelTest.withIsolatedManager(isolatedQueue: true, onDevice: true) { manager, _ in
            let events = ModelTest.Locked([String]())
            manager.localInferenceQueue = LocalInferenceQueue(offload: { events.append("offload") })
            let started = ModelTest.AsyncGate()
            let cancelled = ModelTest.AsyncGate()
            let drainGate = ModelTest.AsyncGate()

            manager.chatServiceFactory = { _, _ in
                ChatServiceSpy(chatHandler: { _ in
                    await started.open()
                    let waitCancel = ModelTest.AsyncGate()
                    await withTaskCancellationHandler {
                        await waitCancel.wait()
                    } onCancel: {
                        Task { await waitCancel.open() }
                    }
                    events.append("infer-cancelled")
                    await cancelled.open()
                    await drainGate.wait()
                    events.append("infer-drained")
                    throw CancellationError()
                })
            }

            let request = Task {
                try await manager.infer(with: "on-device-model", input: ModelTest.ping)
            }
            await started.wait()
            await manager.localInferenceQueue.requestOffload()
            request.cancel()
            await cancelled.wait()

            try await Task.sleep(for: .milliseconds(80))
            #expect(await manager.localInferenceQueue.isBusy)
            #expect(events.value == ["infer-cancelled"])

            await drainGate.open()
            await #expect(throws: CancellationError.self) { _ = try await request.value }
            #expect(await ModelTest.eventually { events.value == ["infer-cancelled", "infer-drained", "offload"] })
            #expect(await ModelTest.eventually { await manager.localInferenceQueue.isBusy == false })
        }
    }

    @Test
    func `rapid 20x cancel-then-retry loop completes with zero overlap and zero hang`() async throws {
        try await ModelTest.withIsolatedManager(isolatedQueue: true, onDevice: true) { manager, _ in
            let stats = ModelTest.Locked((active: 0, maxActive: 0, completed: 0))
            manager.chatServiceFactory = { _, _ in
                ChatServiceSpy(streamHandler: { _ in
                    stats.withLock {
                        $0.active += 1
                        $0.maxActive = max($0.maxActive, $0.active)
                    }
                    let drainGate = ModelTest.AsyncGate()
                    return AnyAsyncSequence(DrainingMockSequence(
                        firstChunk: "Chunk",
                        onCancelled: {
                            Task {
                                try? await Task.sleep(for: .milliseconds(3))
                                await drainGate.open()
                            }
                        },
                        drainGate: drainGate,
                        onDrained: {
                            stats.withLock {
                                $0.active -= 1
                                $0.completed += 1
                            }
                        },
                    ))
                })
            }

            let provider = ChatServiceBridgeProvider(scope: .mlx, manager: manager)
            let model = ChatServiceBridgeProvider.model(identifier: "local-mlx", scope: .mlx, capabilities: [], contextWindow: 8192)
            let context = KWWKAI.Context(systemPrompt: "You are FlowDown.", messages: [.user(KWWKAI.UserMessage(text: "Ping"))])

            try await ModelTest.withTimeout(.seconds(20)) {
                for cycle in 0 ..< 20 {
                    if cycle % 2 == 0 {
                        let gotChunk = ModelTest.AsyncGate()
                        let stream = try await manager.streamingInfer(with: "local-mlx", input: ModelTest.ping, throttleForUI: false)
                        let consumer = Task {
                            for try await _ in stream {
                                await gotChunk.open()
                            }
                        }
                        await gotChunk.wait()
                        consumer.cancel()
                        try await consumer.value
                    } else {
                        let handle = CancellationHandle()
                        let stream = provider.stream(model: model, context: context, options: StreamOptions(cancellation: handle))
                        for await event in stream {
                            if event.type == "text_delta" {
                                handle.cancel(reason: "user")
                            }
                        }
                        let result = await stream.result()
                        #expect(result.stopReason == .aborted)
                        #expect(await manager.localInferenceQueue.isBusy == false)
                    }
                }
            }

            #expect(await ModelTest.eventually { stats.value.completed == 20 })
            #expect(stats.value.active == 0)
            #expect(stats.value.maxActive == 1)
            #expect(await ModelTest.eventually { await manager.localInferenceQueue.isBusy == false })
        }
    }
}
