@testable import ChatClientKit
import Combine
@preconcurrency @testable import FlowDown
import Foundation
@testable import Storage
import Testing
import UIKit

/// Commit 7 retest, A2: long replies streamed on the 6.0 path crashed on the main thread (`__StringStorage deallocated
/// with non-zero retain count`, a String released on one thread while another read it), and a crash lost the reply.
@Suite(.serialized, .globalAppState)
struct FDConvStreamingTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    typealias S = FDConvSessionTests
    typealias Script = FDConvSessionTests.Script

    /// A reply of `thinking` chunks of thinking, then `words` chunks of text, one word each.
    static func longReply(thinking: Int, words: Int) -> [String] {
        [Script.chunk(["role": "assistant", "content": ""])]
            + (0 ..< thinking).map { Script.chunk(["reasoning_content": "step \($0) "]) }
            + (0 ..< words).map { Script.chunk(["content": "word\($0) "]) }
            + [Script.chunk([:], finish: "stop"), Script.done]
    }

    /// The reply streams in many chunks while the message list shows it (`MessageListView` reads the rows on its update
    /// queue, as in the app), a reader of the rows' updates reads every row on a queue of its own (as the list does, but
    /// without the list's later hop to the main thread, which would order its reads before the next change and hide a
    /// race from the sanitizer), and the main thread reads the rows, their versions and the file, as the menus do. Run
    /// under Thread Sanitizer (`-enableThreadSanitizer YES`) it reports any access to what the stream changes from
    /// another thread; without it, it checks the reply arrives whole.
    @Test @MainActor
    func `a long reply streams while the message list and the main thread read the rows`() async throws {
        let script = Script([.stream(Script.text("Hello there.")), .stream(Self.longReply(thinking: 200, words: 1500))])
        try await S.run(script: script) { h in
            try await h.sendAndWait("Hello.")
            let list = MessageListView()
            list.session = h.session
            let counted = Counter()
            let reader = h.session.messagesDidChange.receive(on: DispatchQueue(label: "FDConvStreamingTests.reader")).sink { rows, _ in
                counted.add(rows.reduce(0) { $0 + $1.document.count + $1.reasoningContent.count + $1.toolStatus.message.count })
            }
            defer { reader.cancel() }
            let finished = h.send("Write a long story.")
            var reads = 0
            while !finished.value {
                for row in h.session.messages {
                    reads += row.document.count + row.reasoningContent.count + h.session.previousVersions(of: row).count
                }
                _ = h.session.engine?.store.tree.entries.count
                await Task.yield()
            }
            #expect(reads > 0)
            try await ConvTest.waitUntil(timeout: .seconds(10)) { counted.value > 0 }
            let reply = try #require(h.session.messages.last { $0.role == .assistant })
            #expect(reply.document.hasPrefix("word0 word1 ") && reply.document.contains("word1499"), "\(reply.document.suffix(40))")
            #expect(S.records(h.store.tree).last?.hasPrefix("assistant stop") == true, "\(S.records(h.store.tree).suffix(2))")
            // Let the list take the last update before it goes.
            try await Task.sleep(for: .milliseconds(200))
            withExtendedLifetime(list) {}
        }
    }

    // MARK: The Reply Received So Far

    /// Opens when the test says so: a stream waits on it.
    final class Gate: @unchecked Sendable {
        private let stream: AsyncStream<Void>
        private let continuation: AsyncStream<Void>.Continuation
        init() { (stream, continuation) = AsyncStream.makeStream() }
        func open() { continuation.finish() }
        func wait() async { for await _ in stream {} }
    }

    /// A number added to on one thread and read on another.
    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var total = 0
        func add(_ value: Int) { lock.withLock { total += value } }
        var value: Int { lock.withLock { total } }
    }

    /// A flag set on one thread and read on another.
    final class Latch: @unchecked Sendable {
        private let lock = NSLock()
        private var isSet = false
        func set() { lock.withLock { isSet = true } }
        var value: Bool { lock.withLock { isSet } }
    }

    /// Every update kept beside the file at once, so the draft holds the last chunk.
    @MainActor
    static func withDraftOnEveryUpdate(_ body: () async throws -> Void) async throws {
        let interval = FDConvSession.draftInterval
        FDConvSession.draftInterval = 0
        defer { FDConvSession.draftInterval = interval }
        try await body()
    }

    static let partial = [Script.chunk(["role": "assistant", "reasoning_content": "Let me think."]), Script.chunk(["content": "Partial"])]
    static let rest = [Script.chunk(["content": " answer."]), Script.chunk([:], finish: "stop"), Script.done]

    @MainActor
    static func waitForPartial(_ h: S.Harness, count: Int = 1) async throws {
        try await ConvTest.waitUntil(timeout: .seconds(30)) { h.session.messages.count { $0.role == .assistant && $0.document == "Partial" } == count }
    }

    /// While a reply streams, what arrived is beside the file (`FDConvStore.ReplyDraft`): the record it goes under, the
    /// id its record gets, its thinking and text as its stopped record would hold them. It is gone once the reply is
    /// written, finished or stopped; the draft is never part of the conversation.
    @Test @MainActor
    func `a reply streaming is kept beside the file until it is written, finished or stopped`() async throws {
        try await Self.withDraftOnEveryUpdate {
            try await S.run(script: Script([.held(Self.partial, then: Self.rest), .held(Self.partial, then: Self.rest)])) { h in
                let finished = h.send("Tell me.")
                try await Self.waitForPartial(h)
                let draft = try #require(h.store.readReplyDraft())
                let row = try #require(h.session.messages.last { $0.role == .assistant })
                #expect(draft.id == row.objectId && draft.parentId == h.store.activeLeafId && draft.interruptedId == nil)
                #expect(draft.launchId == FDConvStore.launchId && draft.reply.stopReason == FDConvStore.interruptedStopReason)
                #expect(FDConvDisplayRows.texts(draft.reply.content) == "Partial" && FDConvDisplayRows.thinkingText(draft.reply.content) == "Let me think.")
                let other = try FDConvStore.open(conversationId: h.conversation.id, creation: h.conversation.creation, root: FDConvSession.packageRoot())
                #expect(other.packageURL == h.store.packageURL)
                #expect(try other.recoverReplyDraft() == nil && h.store.readReplyDraft() != nil, "the running process's draft is never recovered")
                h.script.release()
                try await ConvTest.waitUntil(timeout: .seconds(30)) { finished.value }
                #expect(!FileManager.default.fileExists(atPath: h.store.replyDraftURL.path))
                #expect(h.records.filter { $0.hasPrefix("assistant") } == ["assistant stop thinking[Let me think.] Partial answer."], "\(h.records)")

                let stopped = h.send("Again.")
                try await Self.waitForPartial(h)
                #expect(h.store.readReplyDraft() != nil)
                h.session.cancelCurrentTask {}
                try await ConvTest.waitUntil(timeout: .seconds(30)) { stopped.value }
                #expect(!FileManager.default.fileExists(atPath: h.store.replyDraftURL.path))
                #expect(h.records.filter { $0.hasPrefix("assistant") }.last == "assistant aborted thinking[Let me think.] Partial", "\(h.records)")
            }
        }
    }

    /// The app stops mid-reply (a crash; with `background`, after it went to the background, which writes what arrived
    /// as a stopped record at once): the next open writes the draft as the reply's stopped record, as a reply stopped
    /// mid-way gets (one record, the one written at the background when there is one), shows it, and removes the draft. Opened
    /// again, nothing more is written; the conversation goes on from it. The file at that moment is copied, and put back
    /// after the reply finished, its draft marked as written by a process that is gone.
    @Test(arguments: [false, true]) @MainActor
    func `a draft left behind by a crash becomes the stopped reply on the next open, once`(background: Bool) async throws {
        try await Self.withDraftOnEveryUpdate {
            try await S.run(script: Script([.stream(Script.text("Hi.")), .held(Self.partial, then: Self.rest)])) { h in
                try await h.sendAndWait("Hello.")
                let finished = h.send("Tell me more.")
                try await Self.waitForPartial(h)
                if background { S.goToBackgroundAndBack() }
                // What the main thread handed to the conversation's queue reaches the disk first (step 3, commit 3.5).
                try await h.settle()
                let manager = FileManager.default
                let package = h.store.packageURL
                let crashed = manager.temporaryDirectory.appendingPathComponent("crashed-\(UUID().uuidString)", isDirectory: true)
                // The draft is kept beside the folder of conversations (`Local/ReplyDrafts`), not in the package.
                let draftURL = h.store.replyDraftURL
                let crashedDraft = manager.temporaryDirectory.appendingPathComponent("crashed-draft-\(UUID().uuidString).json", isDirectory: false)
                try manager.copyItem(at: package, to: crashed)
                try manager.copyItem(at: draftURL, to: crashedDraft)
                defer {
                    try? manager.removeItem(at: crashed)
                    try? manager.removeItem(at: crashedDraft)
                }
                h.script.release()
                try await ConvTest.waitUntil(timeout: .seconds(30)) { finished.value }

                var draft = try JSONDecoder().decode(FDConvStore.ReplyDraft.self, from: Data(contentsOf: crashedDraft))
                #expect((draft.interruptedId != nil) == background)
                draft.launchId = "a-process-that-crashed"
                try JSONEncoder().encode(draft).write(to: draftURL)
                try manager.removeItem(at: package)
                try manager.copyItem(at: crashed, to: package)

                let expected = ["user Hello.", "assistant Hi.", "user Tell me more.", "assistant Partial"]
                await h.reopen()
                #expect(h.rows == expected, "\(h.rows)")
                #expect(h.records.filter { $0.hasPrefix("assistant") } == ["assistant stop Hi.", "assistant aborted thinking[Let me think.] Partial"], "\(h.records)")
                #expect(h.store.tree.entry(id: draft.interruptedId ?? draft.id) != nil)
                #expect(!manager.fileExists(atPath: h.store.replyDraftURL.path))
                await h.reopen()
                #expect(h.rows == expected, "\(h.rows)")
                #expect(h.records.filter { $0.hasPrefix("assistant") }.count == 2, "\(h.records)")
                #expect(FDConv.piLastLinePath(h.store.tree) == FDConv.livePath(h.store.tree))

                try await h.sendAndWait("Go on.")
                #expect(h.rows.suffix(2) == ["user Go on.", "assistant Done."], "\(h.rows)")
                let body = try #require(h.script.bodies.last)
                #expect(FDConvCoverageTests.assistantTexts(body) == ["Hi.", "Partial"], "\(FDConvCoverageTests.assistantTexts(body))")
            }
        }
    }
}
