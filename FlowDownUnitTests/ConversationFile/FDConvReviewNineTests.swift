@preconcurrency @testable import FlowDown
import Foundation
import KWWKAgent
import KWWKAI
@testable import Storage
import Testing

/// Commit 10's fixes of the review of commit 9 (Ato) in the conversation itself: a reply edited (Edit, Edit Thinking,
/// Rewrite) and then deleted leaves the turn on the reply that remains (H-1), and a reply draft left by a crash is never
/// dropped at launch, however old (L-a). On the 6.0 path with the development switch on. The files of deleted
/// conversations (M-1) and the list of deletions (L-b) are in `FDConvReviewNineFilesTests`.
@Suite(.serialized, .globalAppState)
struct FDConvReviewNineTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    typealias S = FDConvSessionTests
    typealias A = FDConvActionsTests
    typealias R8 = FDConvReviewEightTests
    typealias St = FDConvStreamingTests
    typealias Script = FDConvSessionTests.Script
    typealias Harness = FDConvSessionTests.Harness

    // MARK: H-1: Deleting A Reply That Was Edited

    /// How the reply is changed before it is deleted; each writes a context edit under the active leaf.
    enum Change: String, Sendable, CaseIterable, CustomTestStringConvertible {
        case edit, thinking, rewrite
        var testDescription: String { rawValue }
    }

    /// Changes the reply `id` the way `change` says, through the menu's calls, and waits until its row shows it.
    @MainActor
    static func apply(_ change: Change, to id: String, _ h: Harness) async throws {
        switch change {
        case .edit:
            h.session.update(messageIdentifier: id, content: "Edited.")
            try await ConvTest.waitUntil { h.session.message(for: id)?.document == "Edited." }
        case .thinking:
            h.session.update(messageIdentifier: id, reasoningContent: "New thinking.")
            try await ConvTest.waitUntil { h.session.message(for: id)?.reasoningContent == "New thinking." }
        case .rewrite:
            h.engine.applyRewrite(id, text: "Rewritten.")
            try await ConvTest.waitUntil { h.session.message(for: id)?.document == "Rewritten." }
        }
        try await A.waitIdle(h)
    }

    static func isEdit(_ entry: ConversationEntry) -> Bool {
        if case .contextEdit = entry.body { return true }
        return false
    }

    /// The live selects and context edits below `id`.
    @MainActor
    static func livePointers(below id: String, _ h: Harness) -> [String] {
        h.store.tree.entries.filter { entry in
            !entry.isErased && entry.id != id && (FDConvStore.isSelect(entry) || isEdit(entry)) && h.store.tree.path(to: entry.id).contains { $0.id == id }
        }.map(\.id)
    }

    /// The live context edits whose target is `id`.
    @MainActor
    static func liveEdits(of id: String, _ h: Harness) -> Int {
        h.store.tree.entries.count { entry in
            guard !entry.isErased, case let .contextEdit(targetId, _) = entry.body else { return false }
            return targetId == id
        }
    }

    @MainActor
    static func conversation(_ h: Harness) -> [String] { h.rows.filter { $0.hasPrefix("user") || $0.hasPrefix("assistant") } }

    /// After the deletes: the conversation shows `expected`, the last reply `reply` without a switcher, in the session
    /// and after a reopen (where pi opens the file on the same branch); then the next message goes on below that reply,
    /// with no switcher, and its request carries what is shown.
    @MainActor
    static func expectTurnOn(_ reply: String, showing expected: [String], _ h: Harness) async throws {
        #expect(conversation(h) == expected, "\(h.rows)")
        #expect(try A.versions(h, "assistant \(reply)").isEmpty, "no switcher: \(h.rows)")
        let id = try A.row(h, "assistant \(reply)").objectId
        #expect(h.store.tree.activePath.contains { $0.id == id }, "\(S.records(h.store.tree))")

        await h.reopen()
        #expect(conversation(h) == expected, "\(h.rows)")
        #expect(try A.versions(h, "assistant \(reply)").isEmpty)
        #expect(FDConv.piLastLinePath(h.store.tree) == FDConv.livePath(h.store.tree))

        try await h.sendAndWait("And another.")
        #expect(conversation(h) == expected + ["user And another.", "assistant Next."], "\(h.rows)")
        let next = try A.row(h, "user And another.").objectId
        #expect(R8.messageAbove(next, h) == id, "the new message goes on below \(reply): \(S.records(h.store.tree))")
        #expect(h.session.messages.allSatisfy { h.session.previousVersions(of: $0).isEmpty }, "no switcher: \(h.rows)")
        let body = try #require(h.script.bodies.last)
        #expect(FDConvCoverageTests.assistantTexts(body) == [reply], "\(FDConvCoverageTests.assistantTexts(body))")
    }

    /// The PM's simulator run of commit 9, the simplest sequence, with the default settings (Dynamic System Info on, no
    /// model or tool changed): a reply A, retried as B, B edited, then B deleted. The turn showed no reply ("erased 1
    /// records": B alone), a reopen the same, and the next message went on beside A, A among its versions. Now A shows
    /// without a switcher, after a reopen too, and the next message goes on below A, with no switcher.
    @Test @MainActor
    func `a reply retried, the retry edited, then deleted, leaves the first reply with the default settings`() async throws {
        let script = Script([.stream(Script.text("A.")), .stream(Script.text("B.")), .stream(Script.text("Next."))])
        try await S.run(dynamicInfo: true, script: script) { h in
            try await h.sendAndWait("Name a fruit.")
            h.session.retry(byClearAfter: try A.row(h, "assistant A.").objectId)
            try await A.waitIdle(h)
            let b = try A.row(h, "assistant B.").objectId
            h.session.update(messageIdentifier: b, content: "B, edited.")
            try await ConvTest.waitUntil { h.rows.contains("assistant B, edited.") }
            try await A.waitIdle(h)

            h.session.delete(messageIdentifier: b)
            try await ConvTest.waitUntil { !h.session.messages.contains { $0.objectId == b } }
            try await A.waitIdle(h)
            try await Self.expectTurnOn("A.", showing: ["user Name a fruit.", "assistant A."], h)
        }
    }

    /// Ato's H-1, the first sequence: a reply A, retried as B, the retry writing a system record of its own (with Dynamic
    /// System Info, every retry does); B edited, its thinking edited, or rewritten (a context edit under B); then B
    /// deleted. The edit counted as content below B's system record, which stayed, and was the newest entry there: the
    /// turn opened on it with no reply, and the next message went below the deleted B. Now the edit of B goes with B, and
    /// B's system record with them: A shows without a switcher, after a reopen too, and the next message goes on below A.
    /// Without Dynamic System Info (no system record of B's own), the edit of B goes with B as well.
    @Test(arguments: Change.allCases, [true, false]) @MainActor
    func `a reply edited or rewritten, then deleted, leaves the turn on the reply left`(change: Change, dynamicInfo: Bool) async throws {
        let script = Script([.stream(Script.text("A.")), .stream(Script.text("B.")), .stream(Script.text("Next."))])
        try await S.run(dynamicInfo: dynamicInfo, script: script) { h in
            try await h.sendAndWait("Name a fruit.")
            h.session.retry(byClearAfter: try A.row(h, "assistant A.").objectId)
            try await A.waitIdle(h)
            #expect(Self.conversation(h) == ["user Name a fruit.", "assistant B."], "\(h.rows)")
            #expect(try A.versions(h, "assistant B.") == ["A."])
            let b = try A.row(h, "assistant B.").objectId
            let turnRecord = try #require(h.store.tree.entry(id: b)?.parentId.flatMap { h.store.tree.entry(id: $0) })
            #expect(FDConvStore.isTurnSystemRecord(turnRecord) == dynamicInfo, "the retry wrote a system record of its own: \(S.records(h.store.tree))")

            try await Self.apply(change, to: b, h)
            #expect(Self.liveEdits(of: b, h) == 1)

            h.session.delete(messageIdentifier: b)
            try await ConvTest.waitUntil { !h.session.messages.contains { $0.objectId == b } }
            try await A.waitIdle(h)
            #expect(Self.liveEdits(of: b, h) == 0, "the edit of B goes with it: \(S.records(h.store.tree))")
            #expect(Self.livePointers(below: b, h).isEmpty, "nothing is left below B: \(S.records(h.store.tree))")
            if dynamicInfo { #expect(h.store.tree.entry(id: turnRecord.id)?.isErased == true, "B's system record goes: \(A.liveRecords(h))") }
            try await Self.expectTurnOn("A.", showing: ["user Name a fruit.", "assistant A."], h)
        }
    }

    /// Ato's H-1, the second sequence: the simulator retest's (commit 8, S1) with an edit. A reply A retried as B, C and
    /// D; D deleted (C shows); C edited; A chosen with "Use This Version", then deleted (C shows, edited); then C deleted.
    /// The walk down the selects below C stopped at the edit of C, and the select below the edit stayed: the turn opened
    /// on it with no reply. Now B shows without a switcher, after a reopen too, and the next message goes on below B. With
    /// and without Dynamic System Info.
    @Test(arguments: [false, true]) @MainActor
    func `deleting versions down to one after editing one shows the last one, and the next message goes below it`(dynamicInfo: Bool) async throws {
        let script = Script([.stream(Script.text("A.")), .stream(Script.text("B.")), .stream(Script.text("C.")), .stream(Script.text("D.")), .stream(Script.text("Next."))])
        try await S.run(dynamicInfo: dynamicInfo, script: script) { h in
            @MainActor func replies() -> [String] { h.rows.filter { $0.hasPrefix("assistant") } }
            try await h.sendAndWait("Name a fruit.")
            for previous in ["A.", "B.", "C."] {
                h.session.retry(byClearAfter: try A.row(h, "assistant \(previous)").objectId)
                try await A.waitIdle(h)
            }
            #expect(replies() == ["assistant D."], "\(h.rows)")

            h.session.delete(messageIdentifier: try A.row(h, "assistant D.").objectId)
            try await ConvTest.waitUntil { !h.rows.contains("assistant D.") }
            try await A.waitIdle(h)
            #expect(replies() == ["assistant C."], "\(h.rows)")

            let c = try A.row(h, "assistant C.").objectId
            h.session.update(messageIdentifier: c, content: "C, edited.")
            try await ConvTest.waitUntil { h.rows.contains("assistant C, edited.") }
            #expect(try A.versions(h, "assistant C, edited.").sorted() == ["A.", "B."])

            let shownC = try A.row(h, "assistant C, edited.")
            let versionA = try #require(h.session.previousVersions(of: shownC).first { $0.document == "A." })
            h.session.restorePreviousVersion(id: versionA.id, for: shownC.objectId)
            try await ConvTest.waitUntil { h.rows.contains("assistant A.") }
            h.session.delete(messageIdentifier: try A.row(h, "assistant A.").objectId)
            try await ConvTest.waitUntil { !h.rows.contains("assistant A.") }
            try await A.waitIdle(h)
            #expect(replies() == ["assistant C, edited."], "the edit still shows: \(h.rows)")
            #expect(try A.versions(h, "assistant C, edited.") == ["B."])

            h.session.delete(messageIdentifier: c)
            try await ConvTest.waitUntil { !h.session.messages.contains { $0.objectId == c } }
            try await A.waitIdle(h)
            #expect(Self.livePointers(below: c, h).isEmpty, "no select or edit is left below C: \(S.records(h.store.tree))")
            #expect(Self.liveEdits(of: c, h) == 0)
            try await Self.expectTurnOn("B.", showing: ["user Name a fruit.", "assistant B."], h)
        }
    }

    /// An edit of a reply that is not deleted still shows (no regression): A retried as B; A chosen and edited, B chosen
    /// again, then B deleted. A shows as edited without a switcher, after a reopen too, and the next request sends it
    /// edited.
    @Test @MainActor
    func `an edited version that stays keeps its edit when another is deleted`() async throws {
        let script = Script([.stream(Script.text("A.")), .stream(Script.text("B.")), .stream(Script.text("Next."))])
        try await S.run(dynamicInfo: true, script: script) { h in
            try await h.sendAndWait("Name a fruit.")
            h.session.retry(byClearAfter: try A.row(h, "assistant A.").objectId)
            try await A.waitIdle(h)
            let shownB = try A.row(h, "assistant B.")
            let versionA = try #require(h.session.previousVersions(of: shownB).first { $0.document == "A." })
            h.session.restorePreviousVersion(id: versionA.id, for: shownB.objectId)
            try await ConvTest.waitUntil { h.rows.contains("assistant A.") }
            let a = try A.row(h, "assistant A.").objectId
            h.session.update(messageIdentifier: a, content: "A, edited.")
            try await ConvTest.waitUntil { h.rows.contains("assistant A, edited.") }

            let shownA = try A.row(h, "assistant A, edited.")
            let versionB = try #require(h.session.previousVersions(of: shownA).first { $0.document == "B." })
            h.session.restorePreviousVersion(id: versionB.id, for: shownA.objectId)
            try await ConvTest.waitUntil { h.rows.contains("assistant B.") }
            let b = try A.row(h, "assistant B.").objectId
            h.session.update(messageIdentifier: b, content: "B, edited.")
            try await ConvTest.waitUntil { h.rows.contains("assistant B, edited.") }

            h.session.delete(messageIdentifier: b)
            try await ConvTest.waitUntil { !h.session.messages.contains { $0.objectId == b } }
            try await A.waitIdle(h)
            #expect(Self.liveEdits(of: a, h) == 1, "the edit of A stays: \(S.records(h.store.tree))")
            try await Self.expectTurnOn("A, edited.", showing: ["user Name a fruit.", "assistant A, edited."], h)
        }
    }

    /// An earlier reply edited, then the last reply deleted: the edit (written below the last reply) stays and still
    /// shows, after a reopen too, and the next request sends it, as on today's path, where an edit changes the row.
    @Test @MainActor
    func `an earlier reply edited, then the last reply deleted, still shows its edit`() async throws {
        let script = Script([.stream(Script.text("One.")), .stream(Script.text("Two.")), .stream(Script.text("Three."))])
        try await S.run(dynamicInfo: true, script: script) { h in
            try await h.sendAndWait("First.")
            try await h.sendAndWait("Second.")
            h.session.update(messageIdentifier: try A.row(h, "assistant One.").objectId, content: "One, edited.")
            try await ConvTest.waitUntil { h.rows.contains("assistant One, edited.") }
            let two = try A.row(h, "assistant Two.").objectId
            h.session.delete(messageIdentifier: two)
            try await ConvTest.waitUntil { !h.session.messages.contains { $0.objectId == two } }
            try await A.waitIdle(h)
            let expected = ["user First.", "assistant One, edited.", "user Second."]
            #expect(Self.conversation(h) == expected, "\(h.rows)")
            await h.reopen()
            #expect(Self.conversation(h) == expected, "\(h.rows)")
            try await h.sendAndWait("Third.")
            #expect(Self.conversation(h) == expected + ["user Third.", "assistant Three."], "\(h.rows)")
            let body = try #require(h.script.bodies.last)
            #expect(FDConvCoverageTests.assistantTexts(body) == ["One, edited."], "\(FDConvCoverageTests.assistantTexts(body))")
        }
    }

    // MARK: L-a: A Reply Draft Is Never Dropped At Launch

    /// Ato's L-a: the launch clean-up removed a reply draft left by a process that is gone once it was three days old
    /// (review of commit 8, L6), and with it the half reply a crash had kept, which the next open of the conversation
    /// would have written. Now the launch keeps every draft, however old: the conversation opened days later shows the
    /// stopped reply once, as on the day of the crash, and the draft is gone.
    @Test @MainActor
    func `a days-old reply draft survives the launch and is the stopped reply on the next open`() async throws {
        try await St.withDraftOnEveryUpdate {
            try await S.run(script: Script([.stream(Script.text("Hi.")), .held(St.partial, then: St.rest), .stream(Script.text("Next."))])) { h in
                try await h.sendAndWait("Hello.")
                let finished = h.send("Tell me more.")
                try await St.waitForPartial(h)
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
                draft.launchId = "a-process-that-crashed"
                try JSONEncoder().encode(draft).write(to: draftURL)
                try manager.removeItem(at: package)
                try manager.copyItem(at: crashed, to: package)
                let longAgo = Date().addingTimeInterval(-30 * 24 * 60 * 60)
                try manager.setAttributes([.modificationDate: longAgo], ofItemAtPath: h.store.replyDraftURL.path)

                #expect(FDConvSession.removeDeletedPackages().isEmpty)
                #expect(manager.fileExists(atPath: h.store.replyDraftURL.path), "the launch keeps the draft")

                let expected = ["user Hello.", "assistant Hi.", "user Tell me more.", "assistant Partial"]
                await h.reopen()
                #expect(h.rows == expected, "\(h.rows)")
                let replies = h.store.tree.entries.filter { !$0.isErased && S.reply($0) != nil }.map(S.describe)
                #expect(replies == ["assistant stop Hi.", "assistant aborted thinking[Let me think.] Partial"], "the reply is kept once: \(replies)")
                #expect(!manager.fileExists(atPath: h.store.replyDraftURL.path))
                await h.reopen()
                #expect(h.rows == expected, "\(h.rows)")
                try await h.sendAndWait("Go on.")
                #expect(h.rows.suffix(2) == ["user Go on.", "assistant Next."], "\(h.rows)")
            }
        }
    }
}
