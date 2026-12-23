@preconcurrency @testable import FlowDown
import Combine
import Foundation
@testable import Storage
import Testing
import UIKit

/// Loading the current conversation at launch (Ato 6170): the rows load in the background, the list shows nothing in
/// their place (never a reply's "Thinking…" row), says why when they are not there, and every load ends: opened,
/// downloading, or failed with its reason. Never waiting for ever.
@Suite(.serialized, .globalAppState)
struct ConversationLaunchLoadTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    typealias F = DataAreaFixtures
    typealias Sessions = ConversationDataAreaSessionTests

    @MainActor
    static func listView(for session: ConversationSession) -> MessageListView {
        let listView = MessageListView()
        listView.frame = CGRect(x: 0, y: 0, width: 320, height: 640)
        listView.session = session
        listView.layoutIfNeeded()
        return listView
    }

    @MainActor
    static func showsThinking(_ listView: MessageListView) -> Bool {
        listView.entries.contains { if case .activityReporting = $0 { true } else { false } }
    }

    @MainActor
    static func showsNotice(_ listView: MessageListView, _ id: String) -> Bool {
        listView.entries.contains { if case let .hint(hintID, _) = $0 { hintID == id } else { false } }
    }

    /// A conversation the list knows, with a package of one message on disk.
    @MainActor
    static func listedConversation(_ area: Sessions.Area, title: String) throws -> Conversation.ID {
        let id = F.newId()
        ConversationManager.shared.files.made(Conversation.inMemory(id: id, creation: ConvArea.creation()), info: ConversationInfo(title: title))
        ConversationManager.shared.scanAll()
        try F.package(id: id, entries: ["m1"], root: area.root)
        return id
    }

    /// The first screen's budget, fed by this session's load state; the other parts finish at once. Without `start()` no
    /// time runs, and only the conversation's own load can finish it.
    @MainActor
    static func launch(_ session: ConversationSession, _ cancellables: inout Set<AnyCancellable>, starts: Bool = true) -> LaunchLoadCoordinator {
        let coordinator = LaunchLoadCoordinator()
        session.loadState.first { !$0.isLoading }.sink { _ in coordinator.finish(.conversation) }.store(in: &cancellables)
        if starts { coordinator.start() }
        coordinator.finish(.conversationList)
        coordinator.finish(.models)
        coordinator.finish(.tools)
        return coordinator
    }

    // MARK: Fast, Slow, Failed

    @Test @MainActor
    func `fast load: the rows are there before the budget, and the first screen shows at once`() async throws {
        try await Sessions.withArea("launch-fast") { area in
            let id = try Self.listedConversation(area, title: "Fast")
            var cancellables: Set<AnyCancellable> = []
            let session = ConversationSessionManager.shared.session(for: id)
            let coordinator = Self.launch(session, &cancellables, starts: false)
            await session.waitUntilOpen()
            try await ConvTest.waitUntil(timeout: .seconds(10)) { coordinator.isFinished(.conversation) }
            #expect(session.loadState.value == .loaded)
            coordinator.start()
            #expect(coordinator.isPresented.value, "nothing is left to wait for")
            #expect(session.engine?.store.tree.entry(id: "m1") != nil)
            Sessions.close(id)
        }
    }

    @Test @MainActor
    func `slow load: nothing in place of the rows, the first screen at the budget, then the rows fill in`() async throws {
        try await Sessions.withArea("launch-slow") { area in
            let id = try Self.listedConversation(area, title: "Slow")
            let originalDelay = DataAreaFiles.coordinationDelay
            DataAreaFiles.coordinationDelay = 1.0
            defer { DataAreaFiles.coordinationDelay = originalDelay }
            var cancellables: Set<AnyCancellable> = []
            let session = ConversationSessionManager.shared.session(for: id)
            #expect(session.loadState.value == .loading)
            let listView = Self.listView(for: session)
            let coordinator = Self.launch(session, &cancellables)

            try await ConvTest.waitUntil(timeout: .seconds(2)) { coordinator.isPresented.value }
            let elapsed = try LaunchLoadCoordinatorTests.elapsed(coordinator)
            #expect(elapsed >= LaunchLoadCoordinator.budget - 0.02 && elapsed < LaunchLoadCoordinator.budget + 0.3)
            #expect(!coordinator.isFinished(.conversation), "the first screen did not wait for the slow conversation")
            #expect(session.engine?.isOpening == true)
            #expect(session.activityText.value == nil, "no reply is behind it")
            #expect(!Self.showsThinking(listView), "no Thinking row while the rows load")

            await session.waitUntilOpen()
            try await ConvTest.waitUntil(timeout: .seconds(5)) { coordinator.isFinished(.conversation) }
            #expect(session.loadState.value == .loaded)
            #expect(session.engine?.store.tree.entry(id: "m1") != nil, "the rows fill in")
            #expect(!Self.showsThinking(listView))
            Sessions.close(id)
        }
    }

    @Test @MainActor
    func `failed load: the reason is shown at once, never a spinner`() async throws {
        try await Sessions.withArea("launch-failed") { area in
            let id = try Self.listedConversation(area, title: "Failed")
            // The package holds another conversation: it cannot be opened.
            let package = ConversationPackage.packageURL(root: area.root, conversationId: id, creationMilliseconds: F.creationMs)
            try FileManager.default.removeItem(at: package)
            try ConversationPackage.write(jsonl: F.jsonl(id: F.newId(), entries: ["x1"]), attachments: [:], to: package)
            var cancellables: Set<AnyCancellable> = []
            let session = ConversationSessionManager.shared.session(for: id)
            let listView = Self.listView(for: session)
            let coordinator = Self.launch(session, &cancellables, starts: false)
            await session.waitUntilOpen()
            try await ConvTest.waitUntil(timeout: .seconds(10)) { coordinator.isFinished(.conversation) }
            guard case let .failed(reason) = session.loadState.value else {
                Issue.record("expected a failed load, got \(session.loadState.value)")
                return
            }
            #expect(reason.contains("not \(id.lowercased())"), "the reason names what is wrong: \(reason)")
            coordinator.start()
            #expect(coordinator.isPresented.value, "a failed load is a finished one")
            try await ConvTest.waitUntil(timeout: .seconds(2)) {
                listView.entries.contains { if case .error = $0 { true } else { false } }
            }
            #expect(!Self.showsThinking(listView))
            Sessions.close(id)
        }
    }

    // MARK: The Root Cause

    /// Regression (砍砍 6168/6169): a 5.x conversation opened on a device where the conversion has to wait for iCloud
    /// (here its deletion marker is not downloaded) was handed to the download wait with a package path that does not
    /// exist. The first look found the package missing and stopped silently, leaving the session "downloading" with the
    /// activity row ("Thinking…") for ever. It now says it is downloading, keeps looking, and opens once the wait ends.
    @Test @MainActor
    func `a 5.x conversation whose conversion waits for iCloud says so, and opens once the wait ends`() async throws {
        try await Sessions.withArea("launch-legacy-wait", iCloud: true) { area in
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("launch-legacy-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let seeder = try SQLiteTestSeeder(databaseDir: dir)
            let conversation = try seeder.conversationMake { $0.update(\.title, to: "Legacy wait") }
            _ = try seeder.makeMessage(with: conversation.id) {
                $0.update(\.role, to: .user)
                $0.update(\.document, to: "hello from 5.x")
            }
            try seeder.checkpointAndClose()
            let previousEnv = AppEnvironment.swapForTesting(.init(legacyDatabase: seeder.makeReader()))
            defer {
                AppEnvironment.restoreForTesting(previousEnv)
                try? FileManager.default.removeItem(at: dir)
            }
            let id = conversation.id
            let marker = ConversationDeletion.markerURL(root: area.root, conversationId: id.lowercased())
            let placeholder = try F.placeholder(for: marker)

            let session = ConversationSessionManager.shared.session(for: id)
            let listView = Self.listView(for: session)
            await session.waitUntilOpen()
            let waiting = try #require(session.engine)
            #expect(waiting.isWaitingForDownload)
            #expect(session.loadState.value == .downloading)

            // Past the first look at the (missing) package: before the fix it stopped here for good.
            try await Task.sleep(for: .milliseconds(1500))
            #expect(session.engine === waiting && session.loadState.value == .downloading, "still waiting, and saying so")
            #expect(session.activityText.value == nil && !Self.showsThinking(listView), "no Thinking row")
            try await ConvTest.waitUntil(timeout: .seconds(2)) { Self.showsNotice(listView, "Load.downloading") }

            // iCloud brings what the conversion waited for (no marker: the conversation was not deleted).
            try FileManager.default.removeItem(at: placeholder)
            try await ConvTest.waitUntil(timeout: .seconds(20)) { session.engine !== waiting }
            #expect(session.loadState.value == .loaded)
            #expect(session.messages.contains { $0.role == .user && $0.document.contains("hello from 5.x") })
            try await ConvTest.waitUntil(timeout: .seconds(2)) { !Self.showsNotice(listView, "Load.downloading") }
            Sessions.close(id)
            ConversationManager.shared.deleteConversation(identifier: id)
        }
    }

    /// Regression (砍砍, TestFlight 693/694): a conversation that already has its package opens it at once, whatever its
    /// migration state. Here the path the list computes is missing (the package is named after another creation time) and
    /// its 5.x conversion would wait for iCloud (its deletion marker is not downloaded): it used to stay on the activity row
    /// for ever, and now opens its package. A package of the conversation that is not downloaded is waited for at its own
    /// path and opens once it arrives.
    @Test @MainActor
    func `a conversation whose package is at another path opens it at once, even while its 5.x conversion would wait for iCloud`() async throws {
        try await Sessions.withArea("launch-existing-elsewhere", iCloud: true) { area in
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("launch-elsewhere-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let seeder = try SQLiteTestSeeder(databaseDir: dir)
            let conversation = try seeder.conversationMake { $0.update(\.title, to: "Migrated on 691") }
            _ = try seeder.makeMessage(with: conversation.id) {
                $0.update(\.role, to: .user)
                $0.update(\.document, to: "hello from 5.x")
            }
            try seeder.checkpointAndClose()
            let previousEnv = AppEnvironment.swapForTesting(.init(legacyDatabase: seeder.makeReader()))
            defer {
                AppEnvironment.restoreForTesting(previousEnv)
                try? FileManager.default.removeItem(at: dir)
            }
            let id = conversation.id
            let lower = id.lowercased()
            let computed = FDConvStore.packageURL(conversationId: lower, creation: conversation.creation, root: area.root)
            let existing = try F.package(id: lower, entries: ["m1"], root: area.root)
            #expect(existing != computed && !F.exists(computed))
            let marker = ConversationDeletion.markerURL(root: area.root, conversationId: lower)
            let markerPlaceholder = try F.placeholder(for: marker)
            defer { try? FileManager.default.removeItem(at: markerPlaceholder) }
            let bytesBefore = try Data(contentsOf: ConversationPackage.jsonlURL(package: existing))

            let session = ConversationSessionManager.shared.session(for: id)
            let listView = Self.listView(for: session)
            await session.waitUntilOpen()
            try await ConvTest.waitUntil(timeout: .seconds(2)) { session.loadState.value == .loaded }
            #expect(session.engine?.store.packageURL.standardizedFileURL.path == existing.standardizedFileURL.path)
            #expect(session.engine?.store.tree.entry(id: "m1") != nil, "the rows of the package")
            #expect(!Self.showsThinking(listView))
            #expect(!F.exists(computed), "no second copy")
            #expect(try Data(contentsOf: ConversationPackage.jsonlURL(package: existing)) == bytesBefore, "the package is not rewritten")
            Sessions.close(id)

            // The package is in iCloud and not on this device yet: the session waits for it at its own path.
            try FileManager.default.removeItem(at: existing)
            let packagePlaceholder = try F.placeholder(for: existing)
            let waitingSession = ConversationSessionManager.shared.session(for: id)
            await waitingSession.waitUntilOpen()
            let waiting = try #require(waitingSession.engine)
            #expect(waiting.isWaitingForDownload)
            #expect(waiting.store.packageURL.standardizedFileURL.path == existing.standardizedFileURL.path)
            try FileManager.default.removeItem(at: packagePlaceholder)
            _ = try F.package(id: lower, entries: ["m1", "m2"], root: area.root)
            try await ConvTest.waitUntil(timeout: .seconds(20)) { waitingSession.engine !== waiting }
            #expect(waitingSession.loadState.value == .loaded)
            #expect(waitingSession.engine?.store.tree.entry(id: "m2") != nil)
            #expect(!F.exists(computed), "no second copy")
            Sessions.close(id)
        }
    }

    /// A package that leaves iCloud while it downloads (moved or removed on another device) used to leave the session
    /// waiting for ever too; it now shows why, and still opens if the package comes back.
    @Test @MainActor
    func `a package that is gone while it downloads shows why, and opens if it comes back`() async throws {
        try await Sessions.withArea("launch-gone", iCloud: true) { area in
            let id = F.newId()
            ConversationManager.shared.files.made(Conversation.inMemory(id: id, creation: ConvArea.creation()), info: ConversationInfo(title: "Gone"))
            ConversationManager.shared.scanAll()
            let package = ConversationPackage.packageURL(root: area.root, conversationId: id, creationMilliseconds: F.creationMs)
            let placeholder = try F.placeholder(for: package)
            let session = ConversationSessionManager.shared.session(for: id)
            await session.waitUntilOpen()
            let waiting = try #require(session.engine)
            #expect(session.loadState.value == .downloading)

            try FileManager.default.removeItem(at: placeholder)
            try await ConvTest.waitUntil(timeout: .seconds(5)) {
                if case .failed = session.loadState.value { true } else { false }
            }
            #expect(session.messages.count == 1 && session.messages.first?.role == .assistant, "the reason, in the error row")

            try F.package(id: id, entries: ["m1"], root: area.root)
            try await ConvTest.waitUntil(timeout: .seconds(30)) { session.engine !== waiting }
            #expect(session.loadState.value == .loaded)
            #expect(session.engine?.store.tree.entry(id: "m1") != nil)
            Sessions.close(id)
        }
    }
}
