import AppIntents
@testable import ChatClientKit
import Combine
@preconcurrency @testable import FlowDown
import Foundation
import KWWKAgent
import KWWKAI
import OrderedCollections
import SQLite3
@testable import Storage
import class Storage.Attachment
import Testing
import UIKit
import UniformTypeIdentifiers

/// What the end of a reply does: the notice when it was cut by its limit, and the screen lock.
@Suite(.serialized, .globalAppState)
struct ReplyEndTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    typealias S = FDConvSessionTests
    typealias Script = FDConvSessionTests.Script
    typealias F = DataAreaFixtures

    // MARK: A Reply Cut Short, and the Screen Lock

    /// A reply that ends for `finish`; the hints in the conversation after it.
    @MainActor
    static func hintsAfterReply(finish: String) async throws -> [String] {
        var hints: [String] = []
        let reply = [Script.chunk(["role": "assistant", "content": "The answer is"]), Script.chunk([:], finish: finish), Script.done]
        try await S.run(script: Script([.stream(reply)])) { h in
            try await h.sendAndWait("Tell me.")
            FDConv.report("reply ended by \(finish): rows \(h.rows), records \(h.records)")
            #expect(h.records.contains("assistant \(finish) The answer is"), "what ended the reply is in its record: \(h.records)")
            #expect(h.rows.starts(with: ["user Tell me.", "assistant The answer is"]), "\(h.rows)")
            hints = h.session.messages.filter { $0.role == .hint }.map(\.document)
        }
        return hints
    }

    @Test @MainActor
    func `a reply cut by the output limit is followed by a notice`() async throws {
        let hints = try await Self.hintsAfterReply(finish: "length")
        #expect(hints.count == 1, "hints: \(hints)")
    }

    @Test @MainActor
    func `control: a reply that ends by itself is followed by no notice`() async throws {
        let hints = try await Self.hintsAfterReply(finish: "stop")
        #expect(hints.isEmpty, "\(hints)")
    }

    @Test @MainActor
    func `the screen stays on until the last of two running replies ended`() async throws {
        @MainActor func held() -> Script {
            Script([.held([Script.chunk(["role": "assistant", "content": "Hello"])], then: [Script.chunk([:], finish: "stop"), Script.done])])
        }
        let original = UIApplication.shared.isIdleTimerDisabled
        defer { UIApplication.shared.isIdleTimerDisabled = original }
        try await S.run(script: held()) { a in
            try await ConvTest.withSession(modelID: a.modelID, shouldAutoRename: false, setChatModel: true) { conversation, session in
                let script = held()
                let engine = try #require(session.engine)
                engine.httpClient = script
                let b = S.Harness(conversation: conversation, session: session, modelID: a.modelID, script: script)
                let first = a.send("First."), second = b.send("Second.")
                try await ConvTest.waitUntil(timeout: .seconds(30)) { a.rows.last == "assistant Hello" && b.rows.last == "assistant Hello" }
                let both = UIApplication.shared.isIdleTimerDisabled
                a.script.release()
                try await ConvTest.waitUntil(timeout: .seconds(30)) { first.value }
                let one = UIApplication.shared.isIdleTimerDisabled
                let isRunning = b.session.currentTask != nil && !second.value
                b.script.release()
                try await ConvTest.waitUntil(timeout: .seconds(30)) { second.value }
                let none = UIApplication.shared.isIdleTimerDisabled
                FDConv.report("screen kept on: both replies running \(both), one running \(one), none \(none)")
                #expect(isRunning, "the second reply still ran when the first had ended")
                #expect(one, "kept on while the second reply runs: \(one)")
                #expect(both && !none, "control: kept on with both running (\(both)), not with none (\(none))")
            }
        }
    }

    /// Answers nothing until `release()`, then fails.
    final class HeldHubTransport: HubTransport, @unchecked Sendable {
        private let (gate, opener) = AsyncStream.makeStream(of: Void.self)
        func release() { opener.finish() }

        func data(for _: URLRequest) async throws -> (Data, HTTPURLResponse) {
            for await _ in gate {}
            throw CancellationError()
        }

        func download(_: URLRequest, to _: URL, resumingFrom _: Int64, onLength _: @escaping (Int64) -> Void) async throws { throw CancellationError() }
    }

    /// The screen stays on while a model downloads, whether its page is still shown or not, and for the reply that still
    /// runs when the download ends.
    @Test @MainActor
    func `the screen stays on while a model downloads and until the reply beside it ended`() async throws {
        let original = UIApplication.shared.isIdleTimerDisabled
        defer { UIApplication.shared.isIdleTimerDisabled = original }
        let transport = HeldHubTransport()
        defer { transport.release() }
        let manager = ConversationSessionManager.shared
        let reply = "reply-beside-a-download"
        defer { manager.markSessionCompleted(reply) }
        let model = HubModelSummary(source: .huggingFace, id: "mlx-community/idle-timer", author: "mlx-community", downloads: 1, task: "text-generation")
        let page = HubModelDownloadProgressController(model: model, transport: transport)
        try await withAsyncWindow(makeKey: true) { _, presenter in
            await withCheckedContinuation { continuation in presenter.present(page, animated: false) { continuation.resume() } }
            try await ConvTest.waitUntil { UIApplication.shared.isIdleTimerDisabled }
            await withCheckedContinuation { continuation in page.dismiss(animated: false) { continuation.resume() } }
        }
        #expect(UIApplication.shared.isIdleTimerDisabled, "the download still runs, its page is closed")

        manager.markSessionExecuting(reply)
        transport.release()
        try await ConvTest.waitUntil(timeout: .seconds(30)) { page.downloader.snapshot.error != nil }
        for _ in 0 ..< 5 { await ReplyKeptTests.nextMainTurn() }
        #expect(UIApplication.shared.isIdleTimerDisabled, "the reply still runs")
        manager.markSessionCompleted(reply)
        try await ConvTest.waitUntil { !UIApplication.shared.isIdleTimerDisabled }
    }
}
