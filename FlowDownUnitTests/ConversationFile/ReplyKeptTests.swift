@testable import ChatClientKit
import Combine
@preconcurrency @testable import FlowDown
import Foundation
import KWWKAgent
import KWWKAI
import ListViewKit
import OrderedCollections
import os
@testable import Storage
import class Storage.Attachment
import Testing
import UIKit

/// Messages and replies that must not get lost: tools that share an id, a full disk, a stop while an attachment is stored.
@Suite(.serialized, .globalAppState)
struct ReplyKeptTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    typealias S = FDConvSessionTests
    typealias Script = FDConvSessionTests.Script
    typealias Call = FDConvSessionTests.Call
    typealias Streaming = FDConvStreamingTests
    typealias F = DataAreaFixtures

    @MainActor
    static func nextMainTurn() async {
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
    }

    /// Waits until the store has written, or given up on, what it was handed, and has read its file again if it had to.
    @MainActor
    static func quiet(_ store: FDConvStore) async throws {
        try await ConvTest.waitUntil(timeout: .seconds(15)) { !store.hasAsyncWritesInFlight }
        for _ in 0 ..< 3 {
            try await DataAreaQueue.conversation(store.conversationId).perform {}
            await nextMainTurn()
        }
        try await Task.sleep(for: .milliseconds(300))
    }

    // MARK: Tool Calls That Share an Id

    static let tea = #"{"query":"tea"}"#
    static let milk = #"{"query":"milk"}"#

    /// A send answered with `rounds` of tool calls and then "Both found.", which is on screen before it ends.
    @MainActor
    static func lookUpBoth(_ name: String, rounds: [[Call]], greets: Bool) async throws {
        let answer = Script.Reply.held([Script.chunk(["role": "assistant", "content": "Both found."])], then: [Script.chunk([:], finish: "stop"), Script.done])
        let greeting: [Script.Reply] = greets ? [.stream(Script.text("Hi."))] : []
        let script = Script(greeting + rounds.map { .stream(Script.calls($0)) } + [answer, .stream(Script.text("Welcome."))])
        try await S.run(tools: [PromptCacheTools.lookup], script: script) { h in
            if greets { try await h.sendAndWait("Hello.", tools: true) }
            let finished = h.send("Look up both.", tools: true)
            try await ConvTest.waitUntil(timeout: .seconds(30)) { h.rows.last == "assistant Both found." }
            let streaming = h.rows
            h.script.release()
            try await ConvTest.waitUntil(timeout: .seconds(30)) { finished.value }

            let expected = (greets ? ["user Hello.", "assistant Hi."] : []) + ["user Look up both.", "toolHint ", "toolHint ", "assistant Both found."]
            let ended = h.rows
            FDConv.report("\(name): while it streams \(streaming); once it ended \(ended)")
            #expect(ended == expected, "while it streamed: \(streaming); once it ended: \(ended)")
            let counts = Dictionary(grouping: h.store.tree.entries.map(\.id)) { $0 }.mapValues(\.count).filter { $0.value > 1 }
            #expect(counts.isEmpty, "record ids written more than once: \(counts)")
            if rounds.count > 1 {
                let results = h.session.messages.filter { $0.role == .toolHint }.map(\.toolStatus.message)
                #expect(results == ["Result for tea.", "Result for milk."], "\(results)")
            }
            await h.reopen()
            #expect(h.rows == expected, "opened again: \(h.rows)")

            try await h.sendAndWait("Thanks.", tools: true)
            let body = String(decoding: h.script.bodies.last ?? Data(), as: UTF8.self)
            let sent = ["Look up both.", "Both found.", "Thanks."].filter(body.contains)
            FDConv.report("\(name): of the three texts, the next request holds \(sent)")
            #expect(sent == ["Look up both.", "Both found.", "Thanks."], "the next request holds only \(sent)")
        }
    }

    @Test @MainActor
    func `the answer stays after two rounds of tools whose calls share an id`() async throws {
        try await Self.lookUpBoth("two rounds, one id", rounds: [[Call("call_0", "lookup", Self.tea)], [Call("call_0", "lookup", Self.milk)]], greets: false)
    }

    @Test @MainActor
    func `control: the answer stays after two rounds of tools with ids of their own`() async throws {
        try await Self.lookUpBoth("control, two rounds", rounds: [[Call("call_0", "lookup", Self.tea)], [Call("call_1", "lookup", Self.milk)]], greets: false)
    }

    @Test @MainActor
    func `the conversation stays after one reply that calls two tools with the same id`() async throws {
        try await Self.lookUpBoth("one reply, one id twice", rounds: [[Call("call_0", "lookup", Self.tea), Call("call_0", "lookup", Self.milk)]], greets: true)
    }

    @Test @MainActor
    func `control: the conversation stays after one reply that calls two tools with ids of their own`() async throws {
        try await Self.lookUpBoth("control, one reply", rounds: [[Call("call_0", "lookup", Self.tea), Call("call_1", "lookup", Self.milk)]], greets: true)
    }

    // MARK: A Write That Fails

    /// Makes the next file writes of one conversation fail as on a full disk (`FDConvStore.beforeAsyncFileWrite`).
    final class WriteFaults: @unchecked Sendable {
        private let lock = NSLock()
        private var remaining = 0
        private var attempts: [String] = []

        func fail(next count: Int) { lock.withLock { remaining = count } }
        func stop() { fail(next: 0) }
        var log: [String] { lock.withLock { attempts } }

        fileprivate func check(_ attempt: Int) throws {
            let fails = lock.withLock { () -> Bool in
                let fails = remaining > 0
                if fails { remaining -= 1 }
                attempts.append("attempt \(attempt) \(fails ? "failed" : "written")")
                return fails
            }
            if fails { throw CocoaError(.fileWriteOutOfSpace) }
        }
    }

    @MainActor
    static func withWriteFaults(_ conversationId: String, _ body: @MainActor (WriteFaults) async throws -> Void) async throws {
        let faults = WriteFaults()
        let id = conversationId.lowercased()
        let original = FDConvStore.beforeAsyncFileWrite
        FDConvStore.beforeAsyncFileWrite = { conversation, attempt in
            if conversation.lowercased() == id { try faults.check(attempt) }
        }
        defer { FDConvStore.beforeAsyncFileWrite = original }
        try await body(faults)
    }

    /// The second reply of a conversation is written while every write fails (or none does, for the control).
    @MainActor
    static func finishReply(_ name: String, onFullDisk: Bool) async throws {
        try await Streaming.withDraftOnEveryUpdate {
            try await S.run(script: Script([.stream(Script.text("Hi.")), .held(Streaming.partial, then: Streaming.rest)])) { h in
                try await h.sendAndWait("Hello.")
                try await withWriteFaults(h.conversation.id) { faults in
                    let finished = h.send("Tell me.")
                    try await Streaming.waitForPartial(h)
                    try await h.settle()
                    let earlierDraft = h.store.readReplyDraft().map { FDConvDisplayRows.texts($0.reply.content) }
                    #expect(earlierDraft == "Partial", "the draft is there while the reply streams")
                    let shown = DataAreaNotes<String>()
                    let watching = h.session.messagesDidChange.sink { rows, _ in shown.add(rows.last?.document ?? "") }
                    defer { watching.cancel() }

                    if onFullDisk { faults.fail(next: .max) }
                    h.script.release()
                    try await ConvTest.waitUntil(timeout: .seconds(30)) { finished.value }
                    try await quiet(h.store)

                    let rows = h.rows
                    let draft = h.store.readReplyDraft().map { FDConvDisplayRows.texts($0.reply.content) }
                    let wasShown = shown.all.contains("Partial answer.")
                    FDConv.report("\(name): \(faults.log); the whole reply was on screen: \(wasShown); then rows \(rows), draft \(draft ?? "none")")
                    #expect(wasShown, "the whole reply was on screen at its end")
                    #expect(rows.contains("assistant Partial answer.") || draft == "Partial answer.", "rows: \(rows); draft: \(draft ?? "none"); writes: \(faults.log)")
                    if onFullDisk {
                        let notices = h.session.messages.compactMap { ReplyErrorDocument.description(in: $0.document) }
                        #expect(!notices.isEmpty, "nothing in the conversation says the reply was not saved: \(rows)")
                    }

                    faults.stop()
                    await h.reopen()
                    #expect(h.rows == ["user Hello.", "assistant Hi.", "user Tell me.", "assistant Partial answer."], "opened again: \(h.rows)")
                }
            }
        }
    }

    @Test @MainActor
    func `a finished reply that cannot be written is not lost, and the conversation says so`() async throws {
        try await Self.finishReply("reply on a full disk", onFullDisk: true)
    }

    @Test @MainActor
    func `control: a finished reply that can be written stays`() async throws {
        try await Self.finishReply("control, reply", onFullDisk: false)
    }

    /// A send with tools whose first record (the system record) cannot be written twice, or can; the disk is fine again
    /// before the reply ends.
    @MainActor
    static func finishReplyAfterFault(_ name: String, faulty: Bool) async throws {
        try await Streaming.withDraftOnEveryUpdate {
            let script = Script([.held(Streaming.partial, then: Streaming.rest), .stream(Script.text("Yes."))])
            try await S.run(tools: [PromptCacheTools.lookup], script: script) { h in
                try await h.settle()
                try await withWriteFaults(h.conversation.id) { faults in
                    if faulty { faults.fail(next: 2) }
                    let finished = h.send("Tell me.", tools: true)
                    try await Streaming.waitForPartial(h)
                    try await quiet(h.store)
                    let midway = h.records
                    let log = faults.log
                    #expect(log == (faulty ? ["attempt 1 failed", "attempt 2 failed"] : ["attempt 1 written"]), "one record was written before the reply, the system record: \(log)")

                    h.script.release()
                    try await ConvTest.waitUntil(timeout: .seconds(30)) { finished.value }
                    try await quiet(h.store)
                    let records = h.records
                    let reply = "assistant stop thinking[Let me think.] Partial answer."
                    let draft = h.store.readReplyDraft().map { FDConvDisplayRows.texts($0.reply.content) }
                    FDConv.report("\(name): records mid-reply \(midway); at its end \(records), draft \(draft ?? "none"); writes \(faults.log)")
                    #expect(records.contains(reply), "records: \(records); draft: \(draft ?? "none"); writes: \(faults.log)")
                    if !faulty { #expect(records == ["user Tell me.", "system", reply], "\(records)") }

                    // The disk is fine: the next message and its reply are written.
                    try await h.sendAndWait("Still there?", tools: true)
                    try await quiet(h.store)
                    await h.reopen()
                    #expect(h.rows.suffix(2) == ["user Still there?", "assistant Yes."], "\(h.rows)")
                    #expect(h.rows.contains("assistant Partial answer."), "opened again: \(h.rows)")
                }
            }
        }
    }

    @Test @MainActor
    func `a reply is not lost when only an earlier record of its turn could not be written`() async throws {
        try await Self.finishReplyAfterFault("fault at the start of the turn", faulty: true)
    }

    @Test @MainActor
    func `control: a reply stays when every record of its turn is written`() async throws {
        try await Self.finishReplyAfterFault("control, start of the turn", faulty: false)
    }

    /// Two records appended one under the other below a conversation's history, the first of which cannot be written.
    @MainActor
    static func appendTwo(_ name: String, faulty: Bool) async throws {
        try await DataAreaSandbox.withAsync("history") { sandbox in
            let root = try ConvArea.area(sandbox).conversationsURL
            let id = F.newId()
            try ConversationIndexTests.writeConversation(id: id, messages: [("u1", "user", "Old question"), ("a1", "assistant", "Old answer")], creationMs: F.creationMs, root: root)
            let store = try await DataAreaQueue.conversation(id).perform { try FDConvStore.open(conversationId: id, creation: ConvArea.creation(), root: root) }
            #expect(store.tree.activePath.map(\.id) == ["u1", "a1"])
            try await withWriteFaults(id) { faults in
                if faulty { faults.fail(next: 2) }
                try store.append(.init(id: "first", parentId: "a1", body: ConvArea.user("first", parent: nil, ms: 0, text: "First").body), keepingLastLineOnActiveBranch: false)
                try store.append(.init(id: "second", parentId: "first", body: ConvArea.user("second", parent: nil, ms: 0, text: "Second").body), keepingLastLineOnActiveBranch: false)
                try await quiet(store)
                let path = store.tree.activePath.map(\.id)
                FDConv.report("\(name): active path \(path), writes \(faults.log)")
                #expect(path.starts(with: ["u1", "a1"]), "the conversation is now \(path); writes: \(faults.log)")
            }
        }
    }

    @Test @MainActor
    func `the history stays when a record is written whose parent could not be`() async throws {
        try await Self.appendTwo("parent not written", faulty: true)
    }

    @Test @MainActor
    func `control: the history stays when both records are written`() async throws {
        try await Self.appendTwo("control, both written", faulty: false)
    }

    /// A reply that could not be written is written, whole and once, before the next message; the notice then goes.
    @Test @MainActor
    func `a finished reply that could not be written is written with the next message, and the notice goes`() async throws {
        try await S.run(script: Script([.held(Streaming.partial, then: Streaming.rest), .stream(Script.text("Yes."))])) { h in
            try await Self.withWriteFaults(h.conversation.id) { faults in
                @MainActor func notices() -> [String] { h.session.messages.compactMap { ReplyErrorDocument.description(in: $0.document) } }
                let finished = h.send("Tell me.")
                try await Streaming.waitForPartial(h)
                faults.fail(next: .max)
                h.script.release()
                try await ConvTest.waitUntil(timeout: .seconds(30)) { finished.value }
                try await Self.quiet(h.store)
                #expect(notices().count == 1, "\(h.rows)")

                faults.stop()
                try await h.sendAndWait("Still there?")
                try await Self.quiet(h.store)
                #expect(notices().isEmpty, "\(h.rows)")
                let records = ["user Tell me.", "assistant stop thinking[Let me think.] Partial answer.", "user Still there?", "assistant stop Yes."]
                #expect(h.records == records, "\(h.records)")
                #expect(!FileManager.default.fileExists(atPath: h.store.replyDraftURL.path), "nothing is left to keep beside the file")
                await h.reopen()
                #expect(h.records == records, "opened again: \(h.records)")
            }
        }
    }

    /// A record that is nowhere but in memory is deleted while nothing can be written: it stays deleted, and its text never
    /// gets into the file; what comes after it does.
    @Test @MainActor
    func `a record that could not be written can be deleted`() async throws {
        try await DataAreaSandbox.withAsync("unwritten") { sandbox in
            let root = try ConvArea.area(sandbox).conversationsURL
            let id = F.newId()
            try ConversationIndexTests.writeConversation(id: id, messages: [("u1", "user", "Old question"), ("a1", "assistant", "Old answer")], creationMs: F.creationMs, root: root)
            let store = try await DataAreaQueue.conversation(id).perform { try FDConvStore.open(conversationId: id, creation: ConvArea.creation(), root: root) }
            func shown(_ store: FDConvStore) -> [String] {
                store.tree.activePath.filter { entry in
                    guard !entry.isErased, case .message = entry.body else { return false }
                    return true
                }.map(\.id)
            }
            try await Self.withWriteFaults(id) { faults in
                faults.fail(next: .max)
                try store.append(.init(id: "first", parentId: "a1", body: ConvArea.user("first", parent: nil, ms: 0, text: "First").body))
                try await Self.quiet(store)
                #expect(shown(store) == ["u1", "a1", "first"] && store.unwrittenError != nil, "\(shown(store))")
                try store.erase(["first"])
                try await Self.quiet(store)
                #expect(shown(store) == ["u1", "a1"] && store.unwrittenError == nil, "\(shown(store))")

                faults.stop()
                try store.append(.init(id: "second", parentId: store.activeLeafId, body: ConvArea.user("second", parent: nil, ms: 0, text: "Second").body))
                try await Self.quiet(store)
                #expect(shown(store) == ["u1", "a1", "second"], "\(shown(store))")
                let file = try await DataAreaQueue.conversation(id).perform { try Data(contentsOf: store.jsonlURL) }
                #expect(!String(decoding: file, as: UTF8.self).contains("First"))
                let opened = try await DataAreaQueue.conversation(id).perform { try FDConvStore.open(conversationId: id, creation: ConvArea.creation(), root: root) }
                #expect(shown(opened) == ["u1", "a1", "second"], "opened again: \(shown(opened))")
            }
        }
    }

    enum Ending { case error, stop }

    /// A reply that breaks off (an error, or Stop) after an earlier exchange; its half cannot be written, what follows can.
    @MainActor
    static func breakOff(_ name: String, _ ending: Ending, faulty: Bool) async throws {
        struct Broken: LocalizedError { var errorDescription: String? { "The run broke." } }
        final class Running: @unchecked Sendable {
            var agent: Agent?
            var task: Task<Void, Error>?
        }
        let half = Script.Reply.held([Script.chunk(["role": "assistant", "content": "Hello"])], then: [Script.chunk([:], finish: "stop"), Script.done])
        try await S.run(script: Script([.stream(Script.text("Hi.")), half])) { h in
            try await h.sendAndWait("Hello.")
            try await h.settle()
            try await withWriteFaults(h.conversation.id) { faults in
                @MainActor func waitForHalf() async throws {
                    try await ConvTest.waitUntil(timeout: .seconds(30)) { h.session.messages.contains { $0.role == .assistant && $0.document == "Hello" } }
                }
                let running = Running()
                let original = FDConvSession.runAgent
                defer { FDConvSession.runAgent = original }
                if ending == .error {
                    FDConvSession.runAgent = { agent in
                        running.agent = agent
                        running.task = Task { try await agent.continue() }
                        try await waitForHalf()
                        if faulty { faults.fail(next: 2) }
                        throw Broken()
                    }
                }
                let finished = h.send("Say hello.")
                if ending == .stop {
                    try await waitForHalf()
                    if faulty { faults.fail(next: 2) }
                    h.session.cancelCurrentTask {}
                }
                try await ConvTest.waitUntil(timeout: .seconds(30)) { finished.value }
                running.agent?.abort()
                h.script.release()
                _ = await running.task?.result
                try await quiet(h.store)

                let rows = h.rows
                FDConv.report("\(name): rows \(rows), writes \(faults.log)")
                #expect(rows.starts(with: ["user Hello.", "assistant Hi.", "user Say hello."]), "rows: \(rows); writes: \(faults.log)")
                await h.reopen()
                #expect(h.rows.starts(with: ["user Hello.", "assistant Hi.", "user Say hello."]), "opened again: \(h.rows)")
            }
        }
    }

    @Test @MainActor
    func `the conversation stays when a reply breaks off with an error and its half cannot be written`() async throws {
        try await Self.breakOff("error, half not written", .error, faulty: true)
    }

    @Test @MainActor
    func `control: the conversation stays when a reply breaks off with an error`() async throws {
        try await Self.breakOff("control, error", .error, faulty: false)
    }

    @Test @MainActor
    func `the conversation stays when a reply is stopped and its half cannot be written`() async throws {
        try await Self.breakOff("stop, half not written", .stop, faulty: true)
    }

    @Test @MainActor
    func `control: the conversation stays when a reply is stopped`() async throws {
        try await Self.breakOff("control, stop", .stop, faulty: false)
    }

    // MARK: The Reply Kept Beside the File While Nothing Can Be Written

    /// What the draft on disk holds, once every write has been tried.
    @MainActor
    private static func keptReply(_ h: S.Harness) async throws -> String? {
        try await quiet(h.store)
        return h.store.readReplyDraft().map { FDConvDisplayRows.texts($0.reply.content) }
    }

    @Test @MainActor
    func `the half of a reply that broke off is kept, not the error, while nothing can be written`() async throws {
        let broken = Script.Reply.lost([Script.chunk(["role": "assistant", "content": "Hello"])])
        try await S.run(script: Script([.stream(Script.text("Hi.")), broken, broken, broken])) { h in
            try await h.sendAndWait("Hello.")
            try await Self.withWriteFaults(h.conversation.id) { faults in
                faults.fail(next: .max)
                try await h.sendAndWait("Say hello.")
                let kept = try await Self.keptReply(h)
                #expect(h.rows.contains("assistant Hello") && !h.records.contains("assistant stop Hello"), "it broke off: \(h.rows)")
                #expect(kept == "Hello", "kept beside the file: \(kept ?? "nothing")")

                faults.stop()
                await h.reopen()
                #expect(h.rows == ["user Hello.", "assistant Hi.", "user Say hello.", "assistant Hello"], "opened again: \(h.rows)")
            }
        }
    }

    @Test @MainActor
    func `a finished reply is kept, not the half of a stopped retry, and the newest finished one of two`() async throws {
        let half = Script.Reply.held([Script.chunk(["role": "assistant", "content": "Half"])], then: [Script.chunk([:], finish: "stop"), Script.done])
        try await S.run(script: Script([.stream(Script.text("First answer.")), half, .stream(Script.text("Second answer."))])) { h in
            try await Self.withWriteFaults(h.conversation.id) { faults in
                faults.fail(next: .max)
                try await h.sendAndWait("Tell me.")
                let first = try await Self.keptReply(h)
                #expect(first == "First answer.", "kept beside the file: \(first ?? "nothing")")

                h.session.retry(byClearAfter: try #require(h.session.messages.last).objectId)
                try await ConvTest.waitUntil(timeout: .seconds(30)) { h.rows.last == "assistant Half" }
                h.session.cancelCurrentTask {}
                try await ConvTest.waitUntil(timeout: .seconds(30)) { h.session.currentTask == nil }
                h.script.release()
                let afterStop = try await Self.keptReply(h)
                #expect(afterStop == "First answer.", "kept after the stopped retry: \(afterStop ?? "nothing")")

                h.session.retry(byClearAfter: try #require(h.session.messages.last).objectId)
                try await ConvTest.waitUntil(timeout: .seconds(30)) { h.session.currentTask == nil && h.rows.contains("assistant Second answer.") }
                let afterRetry = try await Self.keptReply(h)
                #expect(afterRetry == "Second answer.", "kept after the retry that finished: \(afterRetry ?? "nothing")")

                faults.stop()
                await h.reopen()
                #expect(h.rows == ["user Tell me.", "assistant Second answer."], "opened again: \(h.rows)")
            }
        }
    }

    /// The whole reply did not fit beside the file either, so all the disk has of it is what was kept as it streamed. What
    /// arrives of the retry is small and would fit there. The disk at that moment is copied and opened again, as after a quit.
    @Test @MainActor
    func `what is kept of a finished reply stays while its retry streams, when the whole reply could not be kept either`() async throws {
        let half = Script.Reply.held([Script.chunk(["role": "assistant", "content": "Half"])], then: [Script.chunk([:], finish: "stop"), Script.done])
        try await Streaming.withDraftOnEveryUpdate {
            try await S.run(script: Script([.held(Streaming.partial, then: Streaming.rest), half])) { h in
                try await Self.withWriteFaults(h.conversation.id) { faults in
                    let manager = FileManager.default
                    let finished = h.send("Tell me.")
                    try await Streaming.waitForPartial(h)
                    try await h.settle()
                    let draftURL = h.store.replyDraftURL
                    let streamed = try #require(h.store.readReplyDraft())

                    let folder = draftURL.deletingLastPathComponent().path
                    let permissions = try #require(try manager.attributesOfItem(atPath: folder)[.posixPermissions])
                    defer { try? manager.setAttributes([.posixPermissions: permissions], ofItemAtPath: folder) }
                    faults.fail(next: .max)
                    try manager.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder)
                    h.script.release()
                    try await ConvTest.waitUntil(timeout: .seconds(30)) { finished.value }
                    try await Self.quiet(h.store)
                    #expect(h.rows.contains("assistant Partial answer."), "\(h.rows)")
                    #expect(h.store.readReplyDraft() == streamed, "the whole reply was not to fit beside the file")
                    try manager.setAttributes([.posixPermissions: permissions], ofItemAtPath: folder)

                    h.session.retry(byClearAfter: try #require(h.session.messages.last).objectId)
                    try await ConvTest.waitUntil(timeout: .seconds(30)) { h.rows.last == "assistant Half" }
                    let whileStreaming = try await Self.keptReply(h)
                    #expect(whileStreaming == "Partial", "kept while the retry streams: \(whileStreaming ?? "nothing")")
                    var left = try #require(h.store.readReplyDraft())
                    left.launchId = "a process that is gone"
                    let package = h.store.packageURL
                    let copy = manager.temporaryDirectory.appendingPathComponent("quit-\(UUID().uuidString)", isDirectory: true)
                    try manager.copyItem(at: package, to: copy)
                    defer { try? manager.removeItem(at: copy) }

                    h.script.release()
                    try await ConvTest.waitUntil(timeout: .seconds(30)) { h.session.currentTask == nil }
                    let afterRetry = try await Self.keptReply(h)
                    #expect(afterRetry == "Half", "kept once the retry finished: \(afterRetry ?? "nothing")")

                    faults.stop()
                    try JSONEncoder().encode(left).write(to: draftURL)
                    try manager.removeItem(at: package)
                    try manager.copyItem(at: copy, to: package)
                    await h.reopen()
                    #expect(h.rows == ["user Tell me.", "assistant Partial"], "opened again: \(h.rows)")
                }
            }
        }
    }

    /// The model says something, looks something up, and is stopped in the middle of its answer.
    @Test @MainActor
    func `the half of an answer is kept, not what was said before the tool ran, while nothing can be written`() async throws {
        let call: [String: Any] = ["index": 0, "id": "call_1", "type": "function", "function": ["name": "lookup", "arguments": Self.tea] as [String: Any]]
        let step = [
            Script.chunk(["role": "assistant", "content": "Let me look that up."]), Script.chunk(["tool_calls": [call]]),
            Script.chunk([:], finish: "tool_calls"), Script.done,
        ]
        let half = Script.Reply.held([Script.chunk(["role": "assistant", "content": "Tea is"])], then: [Script.chunk([:], finish: "stop"), Script.done])
        try await Streaming.withDraftOnEveryUpdate {
            try await S.run(tools: [PromptCacheTools.lookup], script: Script([.stream(step), half])) { h in
                try await Self.withWriteFaults(h.conversation.id) { faults in
                    faults.fail(next: .max)
                    _ = h.send("What is tea?", tools: true)
                    try await ConvTest.waitUntil(timeout: .seconds(60)) { h.rows.last == "assistant Tea is" }
                    #expect(h.rows.contains("assistant Let me look that up."), "\(h.rows)")
                    let streaming = try await Self.keptReply(h)
                    #expect(streaming == "Tea is", "kept while the answer streams: \(streaming ?? "nothing")")

                    h.session.cancelCurrentTask {}
                    try await ConvTest.waitUntil(timeout: .seconds(60)) { h.session.currentTask == nil }
                    h.script.release()
                    let kept = try await Self.keptReply(h)
                    #expect(kept == "Tea is", "kept after the stop: \(kept ?? "nothing")")

                    faults.stop()
                    await h.reopen()
                    #expect(h.rows == ["user What is tea?", "assistant Tea is"], "opened again: \(h.rows)")
                }
            }
        }
    }

    @Test
    func `of the replies that are in no file the answer is kept, or else what there is`() throws {
        func reply(_ id: String, _ stopReason: String) -> PIAssistantMessage {
            let calls: [PIContentBlock] = id == "step" ? [.toolCall(PIToolCallContent(id: "c1", name: "lookup", arguments: .object([:])))] : []
            return PIAssistantMessage(content: [.text(PITextContent(text: id))] + calls, api: "", provider: "", model: "", stopReason: stopReason, timestamp: F.creationMs)
        }
        func line(_ id: String, _ stopReason: String) throws -> ConversationLine {
            try ConversationLine(encoding: ConversationEntry(
                id: id, parentId: "u1", timestamp: ConversationTimestamp.string(milliseconds: F.creationMs), body: .message(.assistant(reply(id, stopReason))),
            ))
        }
        let full = CocoaError(.fileWriteOutOfSpace)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("unwritten-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("draft.json")
        func kept() throws -> String { try JSONDecoder().decode(FDConvStore.ReplyDraft.self, from: Data(contentsOf: url)).id }

        let cases: [(replies: [(id: String, stopReason: String)], kept: String)] = [
            ([("step", "toolUse")], "step"),
            ([("step", "toolUse"), ("half", "aborted")], "half"),
            ([("half", "aborted"), ("step", "toolUse")], "half"),
            ([("whole", "stop"), ("half", "aborted")], "whole"),
            ([("whole", "stop"), ("step", "toolUse")], "whole"),
            ([("step", "toolUse"), ("whole", "stop")], "whole"),
            // Some servers end the step as if it were the answer.
            ([("step", "stop"), ("half", "aborted")], "half"),
            ([("whole", "stop"), ("step", "stop")], "whole"),
        ]
        for (replies, expected) in cases {
            let unwritten = UnwrittenRecords(conversationId: "c", draftURL: url)
            for (id, stopReason) in replies {
                try unwritten.add([line(id, stopReason)], error: full)
                unwritten.keepReply()
            }
            #expect(try kept() == expected, "\(replies)")
            try FileManager.default.removeItem(at: url)
        }

        // Something else that cannot be written meanwhile does not bring the step back.
        let unwritten = UnwrittenRecords(conversationId: "c", draftURL: url)
        try unwritten.add([line("step", "stop")], error: full)
        unwritten.keepReply()
        try unwritten.writeDraft(.init(parentId: "u1", id: "answer", interruptedId: nil, reply: reply("answer", "aborted")))
        try unwritten.add([ConversationLine(encoding: ConvArea.user("u2", parent: "u1", ms: F.creationMs, text: "Next"))], error: full)
        unwritten.keepReply()
        #expect(try kept() == "answer")
    }

    /// The app went to the background mid-reply, so its half is in the file; then nothing can be written any more.
    @Test @MainActor
    func `a finished reply kept beside the file replaces its half that is in the file`() async throws {
        try await S.run(script: Script([.held(Streaming.partial, then: Streaming.rest)])) { h in
            try await Self.withWriteFaults(h.conversation.id) { faults in
                let finished = h.send("Tell me.")
                try await Streaming.waitForPartial(h)
                S.goToBackgroundAndBack()
                try await Self.quiet(h.store)
                #expect(h.records == ["user Tell me.", "assistant aborted thinking[Let me think.] Partial"], "\(h.records)")
                faults.fail(next: .max)
                h.script.release()
                try await ConvTest.waitUntil(timeout: .seconds(30)) { finished.value }
                let kept = try await Self.keptReply(h)
                #expect(kept == "Partial answer.", "kept beside the file: \(kept ?? "nothing")")

                faults.stop()
                await h.reopen()
                #expect(h.rows == ["user Tell me.", "assistant Partial answer."], "opened again: \(h.rows)")
                #expect(h.session.messages.allSatisfy { h.session.previousVersions(of: $0).isEmpty }, "its half is there as another version")
            }
        }
    }

    /// What another device wrote from its records on (`here` of them had arrived when the reply was recovered).
    struct WentOn: Sendable, CustomTestStringConvertible {
        /// The half was written as the app went to the background, so the other device has it and went on below it.
        /// Otherwise it has no reply and asked for one.
        let hasHalf: Bool
        let here: Int
        var testDescription: String { "\(hasHalf ? "below the half" : "with a reply of its own"), \(here) records here" }
        static let all = [true, false].flatMap { hasHalf in [0, 1, 2, 4].map { WentOn(hasHalf: hasHalf, here: $0) } }
    }

    /// The other device went on after the reply was received and before it is recovered here. Both devices end there, in
    /// whatever order its records arrive, and the recovered reply can be seen.
    @Test(arguments: WentOn.all)
    func `a recovered reply does not hide what another device wrote meanwhile`(_ went: WentOn) async throws {
        try await DataAreaSandbox.withAsync("recovered-beside") { sandbox in
            let root = try ConvArea.area(sandbox).conversationsURL
            let id = F.newId(), start = F.creationMs, received = start + 60000
            func reply(_ text: String, _ stopReason: String, ms: Int64) -> PIAssistantMessage {
                PIAssistantMessage(content: [.text(PITextContent(text: text))], api: "", provider: "", model: "", stopReason: stopReason, timestamp: ms)
            }
            func answer(_ id: String, parent: String, ms: Int64, text: String? = nil, stopReason: String = "stop") -> ConversationEntry {
                ConversationEntry(
                    id: id, parentId: parent, timestamp: ConversationTimestamp.string(milliseconds: ms),
                    body: .message(.assistant(reply(text ?? id, stopReason, ms: ms))),
                )
            }
            let question = ConvArea.user("u1", parent: nil, ms: start + 1000, text: "Question")
            let half = answer("half", parent: "u1", ms: start + 30000, text: "Half", stopReason: "aborted")
            var theirs = [
                ConvArea.user("u2", parent: went.hasHalf ? "half" : "r1", ms: start + 300_000, text: "Go on"), answer("r2", parent: "u2", ms: start + 360_000),
                ConvArea.user("u3", parent: "r2", ms: start + 600_000, text: "And on"), answer("r3", parent: "u3", ms: start + 630_000),
            ]
            if !went.hasHalf { theirs.insert(answer("r1", parent: "u1", ms: start + 120_000), at: 0) }
            let shared = went.hasHalf ? [question, half] : [question]
            let file = try ConversationPackage.jsonlURL(package: F.package(id: id, root: root, creationMs: start))
            let before = try shared.reduce(Data(contentsOf: file)) { try ConversationFileWriter.appending($1, to: $0) }
            let elsewhere = try theirs.reduce(before) { try ConversationFileWriter.appending($1, to: $0) }
            let here = went.here == 4 ? theirs.count : went.here
            try theirs.prefix(here).reduce(before) { try ConversationFileWriter.appending($1, to: $0) }.write(to: file)
            let draft = FDConvStore.ReplyDraft(
                parentId: "u1", id: "whole", interruptedId: went.hasHalf ? "half" : nil, reply: reply("Half and whole", "stop", ms: received),
                launchId: FDConvStore.orphanedLaunchId,
            )

            let recovered = try await DataAreaQueue.conversation(id).perform { () throws -> Data in
                let store = try FDConvStore.open(conversationId: id, creation: ConvArea.creation(), root: root)
                try store.writeReplyDraft(draft)
                #expect(try store.recoverReplyDraft() != nil && store.readReplyDraft() == nil)
                store.close()
                let recovered = try Data(contentsOf: file)
                // Opened again, and after the app was stopped before the draft was removed.
                for isDraftLeft in [false, true] {
                    let again = try FDConvStore.open(conversationId: id, creation: ConvArea.creation(), root: root)
                    if isDraftLeft { try again.writeReplyDraft(draft) }
                    #expect(try again.recoverReplyDraft() == nil && again.readReplyDraft() == nil)
                    again.close()
                    #expect(try Data(contentsOf: file) == recovered, "written again, draft left: \(isDraftLeft)")
                }
                return recovered
            }

            func expect(_ data: Data, ends leaf: String, _ when: String) {
                let contents = ConversationFileContents.parse(data)
                let tree = ConversationTree(contents: contents)
                #expect(tree.activeLeafId == leaf, "\(when): \(tree.activePath.map(\.id))")
                let shown = tree.activePath.compactMap { entry -> String? in
                    guard case let .message(.assistant(message)) = entry.body else { return nil }
                    return FDConvDisplayRows.texts(message.content)
                }
                let versions = FDConvDisplayRows.branchVersions(of: tree).values.flatMap(\.self).compactMap { $0["document"] as? String }
                let isBeside = !went.hasHalf && leaf != "whole"
                #expect(shown.contains("Half and whole") == !isBeside && !shown.contains("Half"), "\(when): \(shown)")
                #expect(versions == (isBeside ? ["Half and whole"] : []), "\(when), versions: \(versions)")
            }
            expect(recovered, ends: here == 0 ? (went.hasHalf ? "half" : "whole") : theirs[here - 1].id, "recovered")
            let merged = try ConversationMerge.merge([recovered, elsewhere]).data
            #expect(try ConversationMerge.merge([elsewhere, recovered]).data == merged, "the same on both devices")
            expect(merged, ends: "r3", "synced")

            // The date in the list, and whether a delete made since then holds, go by the latest time.
            let latest = ConversationFileContents.parse(recovered).lines.compactMap(\.timestampMilliseconds).max()
            let expected = here == 0 ? (went.hasHalf ? start + 30000 : received) : ConversationTimestamp.milliseconds(of: theirs[here - 1].timestamp)
            #expect(latest == expected)
        }
    }

    /// The other device has the conversation open, and the half was deleted there in the other case.
    @Test
    func `another device takes the whole reply over its half, and a deleted half stays deleted`() async throws {
        try await DataAreaSandbox.withAsync("recovered-elsewhere") { sandbox in
            let root = try ConvArea.area(sandbox).conversationsURL
            let id = F.newId()
            let file = try ConversationPackage.jsonlURL(package: F.package(id: id, root: root))
            try ConversationFileWriter.appending(ConvArea.user("u1", parent: nil, ms: F.creationMs + 1000, text: "Question"), to: Data(contentsOf: file)).write(to: file)
            func reply(_ text: String) -> PIAssistantMessage {
                PIAssistantMessage(content: [.text(PITextContent(text: text))], api: "", provider: "", model: "", stopReason: "aborted", timestamp: F.creationMs + 60000)
            }
            try await DataAreaQueue.conversation(id).perform {
                let store = try FDConvStore.open(conversationId: id, creation: ConvArea.creation(), root: root)
                try store.appendInterruptedReply(reply("Half"), parentId: "u1", id: "half")
                let other = try FDConvStore.open(conversationId: id, creation: ConvArea.creation(), root: root)
                let half = try Data(contentsOf: file)
                try store.writeReplyDraft(.init(parentId: "u1", id: "whole", interruptedId: "half", reply: reply("Half and whole"), launchId: "a process that is gone"))
                try store.recoverReplyDraft()
                let whole = try ConversationFileContents.parse(Data(contentsOf: file))
                #expect(other.isChanged(by: whole) && other.adopt(whole))
                #expect(other.tree.displayItems().map { $0.entry.id } == ["u1", "half"])
                #expect(other.tree.line(id: "half")?.json["message"]?["content"]?.arrayValue?.first?["text"]?.stringValue == "Half and whole")
                let deleted = ConversationErasure.erase(ids: ["half"], rev: F.creationMs + 90000, in: half)
                let merged = try ConversationMerge.merge([whole.serialized(), deleted])
                #expect(ConversationTree(contents: merged.contents).displayItems().map { $0.entry.id } == ["u1"])
                store.close()
                other.close()
            }
        }
    }

    /// iCloud replaces the file after it was read and before the reply is written into its half: with a version without
    /// the half, with the half erased, or without the question too. The draft goes only once its reply is in the file.
    @Test(arguments: ["no half", "erased half", "no question"])
    func `a reply whose half left the file meanwhile is not lost`(replacement: String) async throws {
        try await DataAreaSandbox.withAsync("recovered-replaced") { sandbox in
            let root = try ConvArea.area(sandbox).conversationsURL
            let id = F.newId()
            let file = try ConversationPackage.jsonlURL(package: F.package(id: id, root: root))
            let empty = try Data(contentsOf: file)
            let question = try ConversationFileWriter.appending(ConvArea.user("u1", parent: nil, ms: F.creationMs + 1000, text: "Question"), to: empty)
            try question.write(to: file)
            func reply(_ text: String) -> PIAssistantMessage {
                PIAssistantMessage(content: [.text(PITextContent(text: text))], api: "", provider: "", model: "", stopReason: "aborted", timestamp: F.creationMs + 60000)
            }
            try await DataAreaQueue.conversation(id).perform {
                let store = try FDConvStore.open(conversationId: id, creation: ConvArea.creation(), root: root)
                try store.appendInterruptedReply(reply("Half"), parentId: "u1", id: "half")
                let half = try Data(contentsOf: file)
                let replaced = switch replacement {
                case "no half": question
                case "erased half": ConversationErasure.erase(ids: ["half"], rev: F.creationMs + 90000, in: half)
                default: empty
                }
                try store.writeReplyDraft(.init(parentId: "u1", id: "whole", interruptedId: "half", reply: reply("Half and whole"), launchId: "a process that is gone"))

                let probe = DataAreaFiles.accessProbe
                defer { DataAreaFiles.accessProbe = probe }
                let isReplaced = OSAllocatedUnfairLock(initialState: false)
                DataAreaFiles.accessProbe = { url in
                    guard url.lastPathComponent == file.lastPathComponent else { return }
                    DataAreaFiles.accessProbe = nil
                    isReplaced.withLock { $0 = (try? replaced.write(to: file)) != nil }
                }
                if replacement == "no question" {
                    #expect(throws: FDConvStore.StoreError.unknownEntry("u1")) { try store.recoverReplyDraft() }
                    #expect(isReplaced.withLock { $0 })
                    #expect(store.readReplyDraft()?.id == "whole")
                    #expect(try Data(contentsOf: file) == replaced)
                    store.close()
                    return
                }
                #expect(try store.recoverReplyDraft()?.id == "whole")
                #expect(isReplaced.withLock { $0 })
                #expect(store.readReplyDraft() == nil)
                #expect(store.tree.displayItems().map { $0.entry.id } == ["u1", "whole"])
                store.close()

                let written = try Data(contentsOf: file)
                #expect(ConversationFileContents.parse(written).lines.last?.json["message"]?["content"]?.arrayValue?.first?["text"]?.stringValue == "Half and whole")
                let again = try FDConvStore.open(conversationId: id, creation: ConvArea.creation(), root: root)
                #expect(try again.recoverReplyDraft() == nil)
                #expect(again.tree.displayItems().map { $0.entry.id } == ["u1", "whole"])
                again.close()
                #expect(try Data(contentsOf: file) == written)
                // The version with the half comes back as a conflict version.
                let merged = try ConversationMerge.merge([written, half])
                #expect(merged.contents.lines.contains { $0.id == "whole" && !$0.isErased })
            }
        }
    }

    // MARK: The Notice

    @Test @MainActor
    func `the notice is not read as the newest reply`() async throws {
        try await S.run(script: Script([.stream(Script.text("Rye bread."))])) { h in
            try await Self.withWriteFaults(h.conversation.id) { faults in
                faults.fail(next: .max)
                try await h.sendAndWait("Which bread?")
                try await Self.quiet(h.store)
                let notice = try #require(h.session.messages.compactMap { ReplyErrorDocument.description(in: $0.document) }.first)
                #expect(h.rows.count == 3, "the reply and the notice below it: \(h.rows)")

                #expect(try await ShortcutUtilities.latestReplyAsync(for: h.conversation) == "Rye bread.")
                #expect(try ShortcutUtilities.latestReply(for: h.conversation) == "Rye bread.")
                #expect(ConversationArchive.chatMessages(in: h.conversation.id).map(S.describe) == ["user Which bread?", "assistant Rye bread."])
                let preview = ConversationManager.shared.recentConversations().first { $0.conversation.id == h.conversation.id }?.messagePreview
                #expect(preview?.contains(notice) != true, "in the list: \(preview ?? "nothing")")

                var exported = ""
                ConversationManager.shared.exportConversation(identifier: h.conversation.id, exportFormat: .markdown) { exported = (try? $0.get()) ?? "" }
                #expect(exported.contains("Rye bread.") && !exported.contains(notice), "\(exported)")

                let titles = ChatServiceSpy()
                try await ConvTest.withChatService(titles) { _ = await h.session.generateConversationMetadata() }
                let asked = String(describing: titles.receivedBodies)
                #expect(asked.contains("Rye bread.") && !asked.contains(notice), "\(asked)")
            }
        }
    }

    @Test @MainActor
    func `Retry on the notice answers the newest message, also when the notice is there again`() async throws {
        let script = Script([.stream(Script.text("One.")), .stream(Script.text("Two.")), .stream(Script.text("Two again."))])
        try await S.run(script: script) { h in
            try await Self.withWriteFaults(h.conversation.id) { faults in
                @MainActor func notice() -> S.Row? { h.session.messages.last { ReplyErrorDocument.description(in: $0.document) != nil } }
                // The message itself is written each time, and the reply before it with it: the notice goes and comes again.
                faults.fail(next: .max)
                try await h.sendAndWait("First.")
                try await Self.quiet(h.store)
                #expect(notice() != nil, "\(h.rows)")
                try await h.sendAndWait("Second.")
                try await Self.quiet(h.store)
                let again = try #require(notice(), "\(h.rows)")

                faults.stop()
                h.session.retry(byClearAfter: again.objectId)
                try await ConvTest.waitUntil(timeout: .seconds(30)) { h.session.currentTask == nil && h.rows.last == "assistant Two again." }
                #expect(h.rows == ["user First.", "assistant One.", "user Second.", "assistant Two again."], "\(h.rows)")
            }
        }
    }

    // MARK: Stop While an Attachment Is Being Stored

    /// Runs `action` on the main thread while the first file of the next message is being stored.
    @MainActor
    static func whileStoring(_ action: @escaping @MainActor @Sendable () -> Void) -> ConvTest.Flag {
        let ran = ConvTest.Flag()
        DataAreaFiles.accessProbe = { url in
            guard url.pathComponents.contains(ConversationFileFormat.attachmentsDirectoryName) else { return }
            DataAreaFiles.accessProbe = nil
            DispatchQueue.main.sync {
                MainActor.assumeIsolated {
                    ran.value = true
                    action()
                }
            }
        }
        return ran
    }

    /// The composer of a conversation, emptied as a send empties it, and the file probe put back after.
    @MainActor
    static func withEmptyComposer(_ h: S.Harness, _ body: @MainActor () async throws -> Void) async throws {
        let id = h.conversation.id
        let probe = DataAreaFiles.accessProbe
        ConversationManager.shared.setRichEditorObject(identifier: id, nil)
        defer {
            DataAreaFiles.accessProbe = probe
            ConversationManager.shared.setRichEditorObject(identifier: id, nil)
        }
        try await body()
    }

    /// Where a message with one image is: in the conversation, or back in the composer.
    @MainActor
    static func whereabouts(_ h: S.Harness, _ text: String) async -> (inConversation: Bool, inComposer: Bool, description: String) {
        func look() -> (Bool, Bool) {
            let object = ConversationManager.shared.getRichEditorObject(identifier: h.conversation.id)
            return (h.records.contains("user \(text) +1 image"), object?.text == text && object?.attachments.count == 1)
        }
        // The composer is filled again a main turn later.
        try? await ConvTest.waitUntil(timeout: .seconds(2)) { look() != (false, false) }
        let (inConversation, inComposer) = look()
        let object = ConversationManager.shared.getRichEditorObject(identifier: h.conversation.id)
        let composer = object.map { "\"\($0.text)\" with \($0.attachments.count) attachments" } ?? "nothing"
        return (inConversation, inComposer, "rows: \(h.rows); records: \(h.records); composer: \(composer)")
    }

    @Test @MainActor
    func `a message stopped while its picture is being stored is not lost`() async throws {
        try await S.run(script: Script([])) { h in
            try await Self.withEmptyComposer(h) {
                let stopped = Self.whileStoring { h.session.cancelCurrentTask {} }
                try await h.sendAndWait("Look.", attachments: [ConvTest.imageAttachment()])
                #expect(stopped.value, "stopped while the picture was being stored")
                let found = await Self.whereabouts(h, "Look.")
                FDConv.report("stop while storing: \(found.description)")
                #expect(found.inConversation || found.inComposer, "\(found.description)")
            }
        }
    }

    @Test @MainActor
    func `control: a message whose picture is stored without a stop is in the conversation`() async throws {
        try await S.run(script: Script([.stream(Script.text("Nice."))])) { h in
            try await Self.withEmptyComposer(h) {
                let seen = Self.whileStoring {}
                try await h.sendAndWait("Look.", attachments: [ConvTest.imageAttachment()])
                #expect(seen.value)
                #expect(h.records == ["user Look. +1 image", "assistant stop Nice."], "\(h.records)")
            }
        }
    }

    @Test @MainActor
    func `a message is not lost when another is sent while its picture is being stored`() async throws {
        try await S.run(script: Script([.stream(Script.text("Second reply."))])) { h in
            try await Self.withEmptyComposer(h) {
                final class Second: @unchecked Sendable { var finished: ConvTest.Flag? }
                let second = Second()
                let sent = Self.whileStoring { second.finished = h.send("Second.") }
                let first = h.send("Look.", attachments: [ConvTest.imageAttachment()])
                try await ConvTest.waitUntil(timeout: .seconds(30)) { first.value && second.finished?.value == true }
                #expect(sent.value)
                #expect(h.records.suffix(2) == ["user Second.", "assistant stop Second reply."], "\(h.records)")
                let found = await Self.whereabouts(h, "Look.")
                FDConv.report("second send while storing: \(found.description)")
                #expect(found.inConversation || found.inComposer, "\(found.description)")
            }
        }
    }

    /// Redo (Edit) of the first of two questions, sent with a picture, stopped while the picture is stored or not.
    @MainActor
    static func redo(_ name: String, stops: Bool) async throws {
        let script = Script([.stream(Script.text("First.")), .stream(Script.text("Second.")), .stream(Script.text("Third.")), .stream(Script.text("Fourth."))])
        try await S.run(script: script) { h in
            try await withEmptyComposer(h) {
                try await h.sendAndWait("Hello.")
                try await h.sendAndWait("Question.")
                let old = h.rows
                #expect(old == ["user Hello.", "assistant First.", "user Question.", "assistant Second."], "\(old)")
                let hello = try #require(h.session.messages.first { S.describe($0) == "user Hello." })
                h.session.noteResending(hello.objectId)
                h.session.deleteCurrentAndAfter(messageIdentifier: hello.objectId)
                try await ConvTest.waitUntil { h.rows.isEmpty }

                let reached = whileStoring { if stops { h.session.cancelCurrentTask {} } }
                try await h.sendAndWait("Edited.", attachments: [ConvTest.imageAttachment()])
                #expect(reached.value)
                let found = await whereabouts(h, "Edited.")
                let kept = h.store.tree.entries.filter { !$0.isErased }.map(S.describe)
                FDConv.report("\(name): \(found.description); in the file: \(kept)")
                #expect(found.inConversation || found.inComposer, "the edited message is gone. \(found.description)")
                #expect(found.inConversation || h.rows.starts(with: old), "the old messages are hidden. rows: \(h.rows); still in the file: \(kept)")

                ConversationManager.shared.setRichEditorObject(identifier: h.conversation.id, nil)
                try await h.sendAndWait("Next.")
                let versions = h.session.messages.flatMap { h.session.previousVersions(of: $0).map(\.document) }
                FDConv.report("\(name), after the next message: rows \(h.rows), previous versions offered \(versions)")
                #expect(found.inConversation || h.rows.starts(with: old) || !versions.isEmpty, "no way back to the old messages. rows: \(h.rows); previous versions offered: \(versions)")
            }
        }
    }

    @Test @MainActor
    func `an edited message stopped while its picture is being stored is not lost and does not hide the old messages`() async throws {
        try await Self.redo("redo stopped while storing", stops: true)
    }

    @Test @MainActor
    func `control: an edited message with a picture is sent beside the old one`() async throws {
        try await Self.redo("control, redo", stops: false)
    }

    // MARK: Deleted While a Picture Is Stored

    enum Deletion: String, CaseIterable, Sendable { case inTheList, onAnotherDevice, everything }

    /// "Erase All Data" on fake keys and folders, begun while the first file is being stored: that file waits until the
    /// erase has stopped the send.
    @MainActor
    private static func eraseWhileStoring(_ session: ConversationSession, in area: any DataArea) -> (began: ConvTest.Flag, erase: Task<Void, Error>) {
        let folder = area.rootURL.deletingLastPathComponent().appendingPathComponent("Erased", isDirectory: true)
        DataMaintenance.secretStore = SecretStore(backend: FakeKeychainBackend())
        DataMaintenance.appGroupCloudModelsURL = { folder.appendingPathComponent("AppGroup", isDirectory: true) }
        DataMaintenance.localModelDirProvider = { folder.appendingPathComponent("LocalModels", isDirectory: true) }
        DataMaintenance.evaluationDeleteHandler = { _ in }
        let began = ConvTest.Flag()
        let (storing, storingBegan) = AsyncStream.makeStream(of: Void.self)
        DataAreaFiles.accessProbe = { url in
            guard url.pathComponents.contains(ConversationFileFormat.attachmentsDirectoryName) else { return }
            DataAreaFiles.accessProbe = nil
            let send = DispatchQueue.main.sync { MainActor.assumeIsolated { session.currentTask } }
            storingBegan.finish()
            let deadline = Date(timeIntervalSinceNow: 30)
            while send?.isCancelled == false, Date() < deadline { Thread.sleep(forTimeInterval: 0.005) }
            began.value = send?.isCancelled == true
        }
        let erase = Task { @MainActor in
            for await _ in storing {}
            try await DataMaintenance.eraseAllData()
        }
        return (began, erase)
    }

    @Test(arguments: Deletion.allCases) @MainActor
    func `a conversation deleted while a picture for it is being stored stays deleted`(_ deletion: Deletion) async throws {
        let model = CloudModel(
            deviceId: Storage.deviceId, model_identifier: "gpt-4.1", endpoint: KWWKParity.endpoint, token: KWWKParity.token,
            context: .medium_64k, capabilities: [.tool, .visual], response_format: .chatCompletions,
        )
        let probe = DataAreaFiles.accessProbe
        let keys = DataMaintenance.secretStore
        let smallFilesArea = SmallFilesCoordinator.shared.activeArea
        func putBack() async {
            DataAreaFiles.accessProbe = probe
            guard deletion == .everything else { return ModelManager.shared.removeCloudModel(identifier: model.id) }
            DataMaintenance.resetHooksForTesting()
            DataMaintenance.secretStore = keys
            await SmallFilesCoordinator.shared.deactivate()
            if let smallFilesArea { await SmallFilesCoordinator.shared.activate(area: smallFilesArea) }
            ModelManager.shared.cloudModels.send(ModelManager.shared.scanCloudModels())
            MCPService.shared.updateFromDatabase()
            ChatTemplateManager.shared.reloadFromStorage()
        }
        do {
            try await AppDataArea.withArea("deleted-while-storing") { area in
                // The erase takes the models and keys of the area that is active there.
                if deletion == .everything { await SmallFilesCoordinator.shared.activate(area: area) }
                ModelManager.shared.insertCloudModel(model)
                try await Self.deleteWhileStoring(deletion, modelID: model.id, in: area)
            }
        } catch {
            await putBack()
            throw error
        }
        await putBack()
    }

    @MainActor
    private static func deleteWhileStoring(_ deletion: Deletion, modelID: String, in area: any DataArea) async throws {
        let manager = ConversationManager.shared
        let root = area.conversationsURL
        let conversation = manager.createNewConversation {
            $0.update(\.title, to: "Deleted")
            $0.update(\.modelId, to: modelID)
            $0.update(\.shouldAutoRename, to: false)
        }
        let id = conversation.id
        let session = ConversationSessionManager.shared.session(for: id)
        await session.waitUntilOpen()
        try await DataAreaQueue.conversation(id).perform {}
        let engine = try #require(session.engine)
        let script = Script([.stream(Script.text("Never sent."))])
        engine.httpClient = script
        session.models.chat = modelID
        let package = engine.store.packageURL
        let marker = ConversationDeletion.markerURL(root: root, conversationId: id)
        try #require(F.exists(package) && !F.exists(marker))

        let reached: ConvTest.Flag
        var erase: Task<Void, Error>?
        switch deletion {
        case .inTheList:
            reached = whileStoring { manager.deleteConversation(identifier: id) }
        case .onAnotherDevice:
            // As iCloud brings it: the marker is there and the package is gone.
            let removed = ConvTest.Flag()
            DataAreaFiles.accessProbe = { url in
                guard url.pathComponents.contains(ConversationFileFormat.attachmentsDirectoryName) else { return }
                DataAreaFiles.accessProbe = nil
                // Not coordinated: this runs inside the coordinated write of the file.
                let data = ConversationDeletion.markerData(deletedAt: ConversationTimestamp.milliseconds(of: Date()))
                let manager = FileManager.default
                try? manager.createDirectory(at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? data.write(to: marker)
                try? manager.removeItem(at: package)
                removed.value = manager.fileExists(atPath: marker.path) && !manager.fileExists(atPath: package.path)
            }
            reached = removed
        case .everything:
            let (began, task) = eraseWhileStoring(session, in: area)
            reached = began
            erase = task
        }

        let finished = ConvTest.Flag()
        session.doInfere(modelID: modelID, inputObject: .init(text: "Look.", attachments: [ConvTest.imageAttachment(), ConvTest.imageAttachment()], options: [.tools: .bool(false)])) {
            finished.value = true
        }
        try await ConvTest.waitUntil(timeout: .seconds(60)) { finished.value }
        try await erase?.value
        await DataAreaQueue.drainAllQueues()
        await AppDataArea.mainTurns()
        await manager.files.activeReconciler?.waitUntilIdle()
        #expect(reached.value, "deleted while the first file was being stored")

        func check(_ when: String) {
            #expect(FDConvStore.packages(root: root).isEmpty && !F.exists(package), "\(when): the file is back")
            // "Erase All Data" on this device's own data writes none: it would delete the conversation in iCloud too.
            #expect(F.exists(marker) == (deletion != .everything), "\(when): the deletion marker")
            #expect(!F.exists(engine.store.replyDraftURL), "\(when): a draft is left")
            #expect(FDConvStore.pendingDeletions(in: FDConvStore.pendingDeletionsURL(root: root)).isEmpty, "\(when): still to be deleted")
            #expect(script.bodies.isEmpty, "\(when): it was sent")
        }
        check("after the send ended")
        if deletion != .onAnotherDevice {
            #expect(manager.conversations.value[id] == nil, "it is in the list")
            #expect(manager.getRichEditorObject(identifier: id)?.hasEmptyContent ?? true, "its message is in the composer")
        }
        try await AppDataArea.relaunch(closing: [id])
        check("after the next launch")
        #expect(manager.conversations.value[id] == nil, "it is in the list after the next launch")
        manager.setRichEditorObject(identifier: id, nil)
    }

    #if !targetEnvironment(macCatalyst)
        /// What the test of a delete in Files saw, noted on the conversation's queue.
        private final class FilesDelete: @unchecked Sendable {
            var run: Task<Void, Never>?
            var isUnderWay = false
            var isRemoving = false
            var nextPictureWaits = false
            var nextPictureWasTried = false
            var wasClosed = true
        }

        /// Waits until something is in line on a conversation's queue behind what runs there now. Nothing tells of it.
        private static func waitForNext(on queue: DataAreaQueue) -> Bool {
            let deadline = Date(timeIntervalSinceNow: 60)
            while Date() < deadline {
                if let work = work(on: queue), work > 1 { return true }
                Thread.sleep(forTimeInterval: 0.002)
            }
            return false
        }

        private static func work(on queue: DataAreaQueue) -> Int? {
            (Mirror(reflecting: queue).descendant("pendingOperations") as? OSAllocatedUnfairLock<Int>)?.withLock { $0 }
        }

        /// The delete removes the file first and stops the send only then, on the main thread. The next picture is stored in
        /// between.
        @Test @MainActor
        func `a conversation deleted in Files stays deleted when its next picture is stored before the send is stopped`() async throws {
            let probe = DataAreaFiles.accessProbe
            let device = try FilesRequestTests.Device("files-deleted-while-storing")
            do { try await Self.deleteInFilesWhileStoring(device) } catch {
                DataAreaFiles.accessProbe = probe
                await device.finish()
                throw error
            }
            DataAreaFiles.accessProbe = probe
            await device.finish()
        }

        /// A conversation of `device` that is about to answer "Never sent.".
        @MainActor
        private static func conversation(on device: FilesRequestTests.Device) async throws -> (session: ConversationSession, engine: FDConvSession, script: Script, modelID: String) {
            try await device.launch()
            let model = CloudModel(
                deviceId: Storage.deviceId, model_identifier: "gpt-4.1", endpoint: KWWKParity.endpoint, token: KWWKParity.token,
                context: .medium_64k, capabilities: [.tool, .visual], response_format: .chatCompletions,
            )
            ModelManager.shared.insertCloudModel(model)
            let conversation = ConversationManager.shared.createNewConversation {
                $0.update(\.title, to: "Deleted")
                $0.update(\.modelId, to: model.id)
                $0.update(\.shouldAutoRename, to: false)
            }
            let session = ConversationSessionManager.shared.session(for: conversation.id)
            await session.waitUntilOpen()
            let engine = try #require(session.engine)
            let script = Script([.stream(Script.text("Never sent."))])
            engine.httpClient = script
            session.models.chat = model.id
            await device.settle()
            return (session, engine, script, model.id)
        }

        private static func pictures(_ count: Int) -> [RichEditorView.Object.Attachment] {
            (1 ... count).map { seed in
                let data = FDConvGeneratedImageTests.png(seed)
                return .init(type: .image, name: "\(seed).png", previewImage: data, imageRepresentation: data, textRepresentation: "", storageSuffix: UUID().uuidString)
            }
        }

        @MainActor
        private static func deleteInFilesWhileStoring(_ device: FilesRequestTests.Device) async throws {
            let (session, engine, script, modelID) = try await conversation(on: device)
            let id = session.id.lowercased()
            let manager = ConversationManager.shared
            let root = device.area.conversationsURL
            let store = engine.store
            let location = store.location
            let package = store.packageURL
            let marker = ConversationDeletion.markerURL(root: root, conversationId: id)
            let areaId = try #require(FilesCopyKeeper.shared.target?.areaId)
            let path = try #require(FDConvStore.relativePath(ofPackage: package, root: root))
            let requests = device.requests
            let queue = DataAreaQueue.conversation(id)
            // Only the send looks for the file from here on.
            engine.watcher?.stop()
            await DataAreaQueue.drainAllQueues()
            try #require(F.exists(package) && !F.exists(marker) && work(on: queue) == 0)

            let seen = FilesDelete()
            let underWay = DispatchSemaphore(value: 0), removing = DispatchSemaphore(value: 0), tried = DispatchSemaphore(value: 0)
            /// Looks once the next picture had its turn on the queue.
            @Sendable func noteNextPicture(until deadline: Date) {
                queue.enqueue {
                    seen.nextPictureWasTried = location.isMissing || F.exists(package)
                    guard !seen.nextPictureWasTried, Date() < deadline else {
                        seen.wasClosed = store.isClosed
                        tried.signal()
                        return
                    }
                    noteNextPicture(until: deadline)
                }
            }
            FilesRequestRunner.shared.setStepHookForTesting { step, _ in
                if step == .begun { underWay.signal() }
            }
            DataAreaFiles.accessProbe = { url in
                guard queue.isCurrent else { return }
                if seen.run == nil, url.pathComponents.contains(ConversationFileFormat.attachmentsDirectoryName) {
                    // The first picture is being stored. The delete is asked for and comes next: the send needs the main
                    // thread to go on, which is held until the file is about to go.
                    seen.run = Task.detached {
                        let now = ConversationTimestamp.milliseconds(of: Date())
                        try? requests.add(FilesRequest(areaId: areaId, createdMs: now, action: .deleteConversation, path: path, conversationId: id))
                        await FilesRequestRunner.shared.run()
                    }
                    seen.isUnderWay = underWay.wait(timeout: .now() + 60) == .success
                    DispatchQueue.main.async { _ = removing.wait(timeout: .now() + 60) }
                } else if seen.run != nil, !seen.isRemoving, url.lastPathComponent == package.lastPathComponent {
                    // The file is about to go. The next picture gets in line behind that, and the main thread is held before
                    // the delete can ask for it.
                    seen.isRemoving = true
                    removing.signal()
                    seen.nextPictureWaits = waitForNext(on: queue)
                    DispatchQueue.main.async { _ = tried.wait(timeout: .now() + 90) }
                    noteNextPicture(until: Date(timeIntervalSinceNow: 60))
                }
            }

            let finished = ConvTest.Flag()
            session.doInfere(modelID: modelID, inputObject: .init(text: "Look.", attachments: pictures(3), options: [.tools: .bool(false)])) { finished.value = true }
            try await ConvTest.waitUntil(timeout: .seconds(180)) { finished.value }
            await seen.run?.value
            await DataAreaQueue.drainAllQueues()
            await AppDataArea.mainTurns()
            #expect(seen.isUnderWay && seen.isRemoving, "deleted while the first picture was being stored")
            #expect(seen.nextPictureWaits && seen.nextPictureWasTried && !seen.wasClosed, "the next picture was stored after the file went and before the send was stopped")
            await device.settle()

            func check(_ when: String) {
                #expect(!F.exists(package) && FDConvStore.packages(root: root).isEmpty, "\(when): the file is back")
                let files = FileManager.default.enumerator(at: device.sandbox.folder, includingPropertiesForKeys: nil)?.compactMap { ($0 as? URL)?.path } ?? []
                let left = files.filter { $0.contains(".fdconv") || $0.contains("/\(ConversationFileFormat.attachmentsDirectoryName)") }
                #expect(left.isEmpty, "\(when): left behind: \(left)")
                #expect(F.exists(marker), "\(when): the deletion marker is gone")
                #expect(!F.exists(store.replyDraftURL), "\(when): a draft is left")
                #expect(FDConvStore.pendingDeletions(in: FDConvStore.pendingDeletionsURL(root: root)).isEmpty, "\(when): still to be deleted")
                #expect(requests.all().isEmpty, "\(when): the delete still waits")
                #expect(manager.conversations.value[id] == nil, "\(when): it is in the list")
                #expect(script.bodies.isEmpty, "\(when): it was sent")
            }
            check("after the send ended")
            #expect(manager.getRichEditorObject(identifier: id)?.hasEmptyContent ?? true, "its message is in the composer")
            await device.quit()
            try await device.launch()
            check("after the next launch")
            manager.setRichEditorObject(identifier: id, nil)
        }
    #endif

    // MARK: The Notice of an Unsaved Reply

    /// In the chat, on an iPhone: the red row is one line with an arrow, and a tap opens the whole reason.
    @Test @MainActor
    func `a tap on the notice of an unsaved reply opens its whole reason`() async throws {
        try await S.run(script: Script([.stream(Script.text("The answer."))])) { h in
            try await Self.withWriteFaults(h.conversation.id) { faults in
                faults.fail(next: .max)
                try await h.sendAndWait("Tell me.")
                try await Self.quiet(h.store)
                let error = try #require(h.store.unwrittenError)
                let notice = String(localized: "This reply hasn't been saved yet: \(error.localizedDescription)")
                #expect(notice.contains(error.localizedDescription))
                try await withAsyncWindow(size: CGSize(width: 390, height: 844), makeKey: true) { window, controller in
                    let chatView = ChatView()
                    chatView.frame = controller.view.bounds
                    controller.view.addSubview(chatView)
                    defer { chatView.prepareForReuse() }
                    chatView.use(conversation: h.conversation.id)
                    func shownRow() -> ErrorMessageView? {
                        chatView.layoutIfNeeded()
                        return chatView.currentMessageListView?.listView.visibleRowViews.lazy.compactMap { $0 as? ErrorMessageView }.first
                    }
                    try await ConvTest.waitUntil(timeout: .seconds(15)) { shownRow() != nil }
                    try await Task.sleep(for: .milliseconds(500))
                    let row = try #require(shownRow())
                    let button = try #require(row.contentView.subviews.first as? UIControl)
                    let label = try #require(button.subviews.compactMap { $0 as? UILabel }.first), arrow = try #require(button.subviews.compactMap { $0 as? UIImageView }.first)
                    #expect(label.text == ErrorMessageView.line(of: notice) && label.numberOfLines == 1)
                    #expect(arrow.image != nil && arrow.bounds.width > 0 && button.accessibilityLabel == label.text)
                    #expect(window.hitTest(button.convert(CGPoint(x: button.bounds.midX, y: button.bounds.midY), to: window), with: nil) === button, "something is over the row")

                    button.sendActions(for: .touchUpInside)
                    let reason = try #require(controller.presentedViewController as? ErrorDetailController)
                    try await ConvTest.waitUntil { reason.viewIfLoaded?.window != nil && !reason.isBeingPresented }
                    let text = try #require(reason.view.subviews.compactMap { $0 as? UITextView }.first)
                    #expect(reason.details == notice && text.text == notice)
                    #expect(text.isScrollEnabled || text.contentSize.height <= text.bounds.height + 1, "\(text.contentSize) in \(text.bounds)")
                    await withCheckedContinuation { continuation in reason.dismiss(animated: false) { continuation.resume() } }
                }
            }
        }
    }

    // MARK: The Longest Reply

    @Test
    func `a reply may stream as long as the app allows elsewhere`() {
        let configuration = KWWKPerRequestHTTPClient.configuration()
        let limits = [configuration.timeoutIntervalForRequest, configuration.timeoutIntervalForResource]
        FDConv.report("timeouts: request \(limits[0]), resource \(limits[1]), ModelManager.streamingTimeout \(ModelManager.streamingTimeout)")
        #expect(limits == [ModelManager.streamingTimeout, ModelManager.streamingTimeout], "request and resource: \(limits)")
    }
}
