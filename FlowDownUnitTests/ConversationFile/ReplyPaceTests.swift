@testable import ChatClientKit
import Combine
@preconcurrency @testable import FlowDown
import Foundation
import KWWKAI
import OrderedCollections
@testable import Storage
import Testing
import UIKit

/// How often a running reply redraws the list and updates the Live Activity.
@Suite(.serialized, .globalAppState)
struct ReplyPaceTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    typealias F = DataAreaFixtures
    typealias S = FDConvSessionTests
    typealias Script = FDConvSessionTests.Script
    typealias Conv = ConversationIndexTests
    typealias Safety = ConversationPackageSafetyTests
    typealias Sessions = ConversationDataAreaSessionTests
    typealias Requests = ConversationDownloadRequestTests

    /// The counts, in the log whether the test passes or not.
    static func note(_ text: String) { print("COUNT \(text)") }

    static func rounded(_ values: [Double]) -> String { "[" + values.map { String(format: "%.1f", $0) }.joined(separator: ", ") + "]" }

    // MARK: The Message List, Told Once per Received Piece

    /// kwwk's HTTP seam: the pieces one after another, `interval` apart (zero: all at once).
    final class PacedClient: HTTPClient, @unchecked Sendable {
        let pieces: [String]
        let interval: Duration
        init(_ pieces: [String], every interval: Duration) {
            self.pieces = pieces
            self.interval = interval
        }

        func stream(url: URL, method _: String, headers _: [String: String], body _: Data?, cancellation _: CancellationHandle?) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, Swift.Error>) {
            let (pieces, interval) = (pieces, interval)
            return (Script.ok(url), AsyncThrowingStream<Data, Swift.Error> { continuation in
                let task = Task.detached {
                    for piece in pieces {
                        continuation.yield(Data(piece.utf8))
                        if interval > .zero { try? await Task.sleep(for: interval) }
                    }
                    continuation.finish()
                }
                continuation.onTermination = { _ in task.cancel() }
            })
        }
    }

    /// The values of `messagesDidChange`, and how many of them show the reply with other text than the one before.
    final class Values: @unchecked Sendable {
        private let lock = NSLock()
        private var total = 0
        private var states = 0
        private var length = -1
        func add(_ rows: [S.Row]) {
            let now = rows.last.map { $0.role == .assistant ? $0.document.count + $0.reasoningContent.count : -1 } ?? -1
            lock.withLock {
                total += 1
                if now > 0, now != length { states += 1 }
                length = now
            }
        }

        var all: Int { lock.withLock { total } }
        var replyStates: Int { lock.withLock { states } }
    }

    /// Streams a reply on the 6.0 path and counts what the message list is sent (`MessageListView` subscribes to
    /// `messagesDidChange` and takes every value: no throttle, no "latest only").
    @MainActor
    static func streamed(thinking: Int, words: Int, every interval: Duration) async throws -> Values {
        let values = Values()
        try await S.run(script: Script([])) { h in
            h.engine.httpClient = PacedClient(FDConvStreamingTests.longReply(thinking: thinking, words: words), every: interval)
            let sink = h.session.messagesDidChange.sink { rows, _ in values.add(rows) }
            defer { sink.cancel() }
            let finished = h.send("Write a story.")
            try await ConvTest.waitUntil(timeout: .seconds(180)) { finished.value }
            let reply = try #require(h.session.messages.last { $0.role == .assistant })
            #expect(reply.document.contains("word\(words - 1)"), "the reply arrived whole")
        }
        return values
    }

    /// The same pieces through the pacing 5.x used for every reply (`streamingInfer`, `throttleForUI` true by default,
    /// `BalancedEmitter`): how many it hands on. 5.x told the list once for each (`doMainInferenceOnce`, `requestUpdate`).
    @MainActor
    static func handedOnBy5x(thinking: Int, words: Int, every interval: Duration) async throws -> Int {
        let pieces = (0 ..< thinking).map { ChatResponseChunk.reasoning("step \($0) ") } + (0 ..< words).map { ChatResponseChunk.text("word\($0) ") }
        let service = ChatServiceSpy(streamHandler: { _ in
            AnyAsyncSequence(AsyncThrowingStream<ChatResponseChunk, Swift.Error> { continuation in
                let task = Task.detached {
                    for piece in pieces {
                        continuation.yield(piece)
                        if interval > .zero { try? await Task.sleep(for: interval) }
                    }
                    continuation.finish()
                }
                continuation.onTermination = { _ in task.cancel() }
            })
        })
        var count = 0
        var text = ""
        try await ConvTest.withChatService(service) {
            let stream = try await ModelManager.shared.streamingInfer(with: "model", input: [.user(content: .text("Write a story."))])
            for try await chunk in stream {
                count += 1
                if case let .text(value) = chunk { text += value }
            }
        }
        #expect(text.contains("word\(words - 1)"), "the reply arrived whole")
        return count
    }

    /// `milliseconds` between two pieces: 0 is a reply that arrives all at once, 5 is 200 pieces a second.
    @Test(arguments: [0, 5]) @MainActor
    func `a long reply is redrawn at a steady pace, not once for every received piece`(milliseconds: Int) async throws {
        let interval = Duration.milliseconds(milliseconds)
        let now = try await Self.streamed(thinking: 200, words: 1500, every: interval)
        let before = try await Self.handedOnBy5x(thinking: 200, words: 1500, every: interval)
        let text = "1700 pieces, \(milliseconds) ms apart: 6.0 sent the list \(now.all) values, \(now.replyStates) of them another state of the reply; 5.x's pacing hands on \(before)"
        Self.note(text)
        #expect(now.replyStates <= 2 * before, "\(text)")
    }

    @Test @MainActor
    func `control: a reply of one piece sends the list a handful of values`() async throws {
        let now = try await Self.streamed(thinking: 0, words: 1, every: .zero)
        Self.note("control, 1 piece: \(now.all) values, \(now.replyStates) of them another state of the reply")
        #expect(now.all <= 20 && now.replyStates >= 1, "\(now.all) values, \(now.replyStates) states")
    }

    @MainActor
    static func withShowInterval(_ interval: TimeInterval, _ body: () async throws -> Void) async throws {
        let original = FDConvSession.showInterval
        FDConvSession.showInterval = interval
        defer { FDConvSession.showInterval = original }
        try await body()
    }

    /// However long the pace, the first piece shows at once and the end of the reply shows all of it.
    @Test @MainActor
    func `a long reply shows its first piece at once and is whole at its end, whatever the pace`() async throws {
        try await Self.withShowInterval(60) {
            let values = Values()
            try await S.run(script: Script([])) { h in
                h.engine.httpClient = PacedClient(FDConvStreamingTests.longReply(thinking: 200, words: 1500), every: .zero)
                let sink = h.session.messagesDidChange.sink { rows, _ in values.add(rows) }
                defer { sink.cancel() }
                let finished = h.send("Write a story.")
                try await ConvTest.waitUntil(timeout: .seconds(180)) { finished.value }
                let reply = try #require(h.session.messages.last { $0.role == .assistant })
                #expect(reply.document == (0 ..< 1500).map { "word\($0) " }.joined())
                #expect(reply.reasoningContent == (0 ..< 200).map { "step \($0) " }.joined())
            }
            Self.note("1700 pieces, 60 s pace: \(values.all) values, \(values.replyStates) of them another state of the reply")
            #expect(values.all <= 20 && values.replyStates >= 2, "\(values.all) values, \(values.replyStates) states")
        }
    }

    /// A piece that came within the pace shows without another one after it: a slow model's last words are not held back.
    @Test @MainActor
    func `the last piece received shows while the reply goes on`() async throws {
        try await Self.withShowInterval(0.3) {
            let pieces = [Script.chunk(["role": "assistant", "content": "Hello"]), Script.chunk(["content": " world"])]
            try await S.run(script: Script([.held(pieces, then: [Script.chunk([:], finish: "stop"), Script.done])])) { h in
                let finished = h.send("Say hello.")
                try await ConvTest.waitUntil(timeout: .seconds(30)) { h.rows.last == "assistant Hello world" }
                #expect(!finished.value)
                h.script.release()
                try await ConvTest.waitUntil(timeout: .seconds(30)) { finished.value }
            }
        }
    }

    /// kwwk asks again after the connection dropped: the new reply's first piece shows at once, and nothing of the old one
    /// that was still to be shown comes back.
    @Test @MainActor
    func `a reply asked for again starts over on screen`() async throws {
        let restore = S.allowingOneRetry()
        defer { restore() }
        try await Self.withShowInterval(60) {
            let old = [Script.chunk(["role": "assistant", "content": "Old"]), Script.chunk(["content": " words"])]
            let new = Script.Reply.held([Script.chunk(["role": "assistant", "content": "New"])], then: [Script.chunk([:], finish: "stop"), Script.done])
            try await S.run(script: Script([.lost(old), new])) { h in
                let finished = h.send("Say hello.")
                try await ConvTest.waitUntil(timeout: .seconds(30)) { h.rows.last == "assistant New" }
                #expect(!finished.value)
                h.script.release()
                try await ConvTest.waitUntil(timeout: .seconds(30)) { finished.value }
                #expect(h.records == ["user Say hello.", "assistant stop New"], "\(h.records)")
            }
        }
    }

    // MARK: The Live Activity, Updated Once per Received Piece

    #if canImport(ActivityKit) && os(iOS) && !targetEnvironment(macCatalyst)
        final class ActivitySpy: LiveActivityControlling, @unchecked Sendable {
            private let lock = NSLock()
            private var requested: [FlowDownWidgetsAttributes.ContentState] = []
            private var updated: [FlowDownWidgetsAttributes.ContentState] = []
            func request(_ state: FlowDownWidgetsAttributes.ContentState) { lock.withLock { requested.append(state) } }
            func update(state: FlowDownWidgetsAttributes.ContentState) async { lock.withLock { updated.append(state) } }
            func endImmediately() async {}
            var requests: [FlowDownWidgetsAttributes.ContentState] { lock.withLock { requested } }
            var updates: [FlowDownWidgetsAttributes.ContentState] { lock.withLock { updated } }
        }

        @MainActor
        static func activityService(_ spy: ActivitySpy, updateInterval: TimeInterval = 1) -> LiveActivityService {
            LiveActivityService(
                existingActivityProvider: { nil },
                activityControllerFactory: { _, state in
                    spy.request(state)
                    return spy
                },
                executingSessionCountProvider: { 1 },
                authorizationProvider: { true },
                updateInterval: updateInterval,
            )
        }

        /// One call per piece, as `ConversationSessionManager.countIncomingTokens` makes them (`FDConvSession.update` calls
        /// it for every piece with text; the test above shows it runs once per piece).
        @Test @MainActor
        func `the Live Activity is updated now and then during a reply, not once for every received piece`() async throws {
            let spy = ActivitySpy()
            let service = Self.activityService(spy)
            for count in 1 ... 500 { service.update(conversationCount: 1, streamingSessionTextCount: count) }
            _ = await FlowDownTestContext.waitUntil(timeout: .seconds(5)) { spy.updates.count >= 499 }
            let text = "500 pieces, handed over in one go: \(spy.requests.count) request and \(spy.updates.count) updates of the Live Activity"
            Self.note(text)
            #expect(spy.requests.count == 1)
            #expect(spy.updates.count <= 5, "\(text)")
            withExtendedLifetime(service) {}
        }

        /// The newest state is sent as the app leaves, and the end of the last reply at once, after what was sent before it.
        @Test @MainActor
        func `the Live Activity has the newest state as the app leaves and as the last reply ends`() async throws {
            let spy = ActivitySpy()
            let service = Self.activityService(spy, updateInterval: 60)
            for count in 1 ... 500 { service.update(conversationCount: 1, streamingSessionTextCount: count) }
            service.appWillEnterBackground()
            _ = await FlowDownTestContext.waitUntil(timeout: .seconds(5)) { spy.updates.last?.streamingSessionTextCount == 500 }
            #expect(spy.updates.map(\.streamingSessionTextCount) == [500], "\(spy.updates.count) updates")
            service.update(conversationCount: 1, streamingSessionTextCount: 501)
            service.update(conversationCount: 0, streamingSessionTextCount: 0)
            _ = await FlowDownTestContext.waitUntil(timeout: .seconds(5)) { spy.updates.last?.conversationCount == 0 }
            #expect(spy.updates.map(\.conversationCount) == [1, 0], "\(spy.updates.count) updates")
            withExtendedLifetime(service) {}
        }

        @Test @MainActor
        func `the newest state reaches the Live Activity without another piece`() async throws {
            let spy = ActivitySpy()
            let service = Self.activityService(spy, updateInterval: 0.2)
            for count in 1 ... 50 { service.update(conversationCount: 1, streamingSessionTextCount: count) }
            _ = await FlowDownTestContext.waitUntil(timeout: .seconds(5)) { spy.updates.last?.streamingSessionTextCount == 50 }
            #expect(spy.updates.map(\.streamingSessionTextCount) == [50], "\(spy.updates.count) updates")
            withExtendedLifetime(service) {}
        }

        @Test @MainActor
        func `control: a second conversation answering reaches the Live Activity with one update`() async throws {
            let spy = ActivitySpy()
            let service = Self.activityService(spy)
            service.update(conversationCount: 1, streamingSessionTextCount: 5)
            service.update(conversationCount: 2, streamingSessionTextCount: 5)
            _ = await FlowDownTestContext.waitUntil(timeout: .seconds(5)) { !spy.updates.isEmpty }
            #expect(spy.requests.count == 1 && spy.updates.map(\.conversationCount) == [2], "\(spy.requests.count) requests, \(spy.updates.count) updates")
            withExtendedLifetime(service) {}
        }
    #endif
}
