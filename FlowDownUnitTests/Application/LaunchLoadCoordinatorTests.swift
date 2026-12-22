@preconcurrency @testable import FlowDown
import Combine
import Foundation
import Testing

/// The cold launch's budget (Ato 6170): the first screen shows when the current conversation, the conversation list,
/// the models and the tools are loaded, or after `LaunchLoadCoordinator.budget` at the latest; what finishes after it
/// fills in.
@MainActor
struct LaunchLoadCoordinatorTests {
    typealias Part = LaunchLoadCoordinator.Part

    static func elapsed(_ coordinator: LaunchLoadCoordinator) throws -> TimeInterval {
        let started = try #require(coordinator.startedAt)
        let presented = try #require(coordinator.presentedAt)
        return presented.timeIntervalSince(started)
    }

    @Test
    func `the budget is half a second, a constant`() {
        #expect(LaunchLoadCoordinator.budget == 0.5)
    }

    @Test
    func `fast load: everything done before the budget shows the first screen at once`() async throws {
        let coordinator = LaunchLoadCoordinator()
        coordinator.start()
        #expect(!coordinator.isPresented.value)
        try await Task.sleep(for: .milliseconds(50))
        for part in Part.allCases {
            #expect(!coordinator.isPresented.value, "waits for every part")
            coordinator.finish(part)
        }
        #expect(coordinator.isPresented.value, "shown as soon as the last part is done")
        #expect(try Self.elapsed(coordinator) < LaunchLoadCoordinator.budget)
    }

    @Test
    func `slow load: the first screen shows at the budget, and a late part fills in after`() async throws {
        let coordinator = LaunchLoadCoordinator()
        var presentedParts: Set<Part>?
        coordinator.whenPresented { presentedParts = coordinator.finishedParts.value }
        coordinator.start()
        coordinator.finish(.conversationList)
        coordinator.finish(.models)
        coordinator.finish(.tools)
        try await ConvTest.waitUntil(timeout: .seconds(2)) { coordinator.isPresented.value }
        let elapsed = try Self.elapsed(coordinator)
        #expect(elapsed >= LaunchLoadCoordinator.budget - 0.02 && elapsed < LaunchLoadCoordinator.budget + 0.3)
        #expect(presentedParts == [.conversationList, .models, .tools], "shown without the conversation")

        try await Task.sleep(for: .milliseconds(300))
        coordinator.finish(.conversation)
        #expect(coordinator.allFinished && coordinator.isFinished(.conversation))
        #expect(try Self.elapsed(coordinator) == elapsed, "a late part does not show the screen again")
    }

    @Test
    func `parts finished before the budget starts show the first screen when it starts`() {
        let coordinator = LaunchLoadCoordinator()
        Part.allCases.forEach(coordinator.finish)
        #expect(!coordinator.isPresented.value)
        coordinator.start()
        #expect(coordinator.isPresented.value)
    }

    @Test
    func `nothing loading shows no load notice, downloading and slow opens say so`() {
        #expect(MessageListView.loadNotice(for: .loading) == nil, "no Thinking row while the rows load")
        #expect(MessageListView.loadNotice(for: .loaded) == nil)
        #expect(MessageListView.loadNotice(for: .failed("reason")) == nil, "the reason is the session's error row")
        guard case let .hint(_, downloading)? = MessageListView.loadNotice(for: .downloading) else {
            Issue.record("downloading shows a notice")
            return
        }
        #expect(downloading == String(localized: "This conversation is still downloading from iCloud. It will appear here when the download finishes."))
        guard case .hint? = MessageListView.loadNotice(for: .loadingSlowly) else {
            Issue.record("a slow open shows a notice")
            return
        }
    }
}
