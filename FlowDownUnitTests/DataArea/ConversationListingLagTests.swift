import Combine
@preconcurrency @testable import FlowDown
import Foundation
import OrderedCollections
@testable import Storage
import Testing

/// iCloud's listing lags the disk by seconds: a conversation it does not have yet must never leave the list, and one it
/// describes as it was must not go back to that. Listings are pushed by a fake scanner; every published list is recorded.
@Suite(.serialized, .globalAppState)
struct ConversationListingLagTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    typealias F = DataAreaFixtures
    typealias FakeScanner = ConversationIndexTests.FakeScanner

    // MARK: Support

    /// Every list published from its creation on, with the conversation selected at that moment.
    @MainActor
    private final class Emissions {
        private(set) var all: [(ids: Set<String>, selected: String?)] = []
        private var cancellable: AnyCancellable?

        init() {
            cancellable = ConversationManager.shared.conversations.sink { [weak self] list in
                self?.all.append((Set(list.keys), ChatSelection.shared.latestSelection.identifier))
            }
        }

        func missing(_ id: String) -> Int { all.count { !$0.ids.contains(id) } }

        /// Lists without the conversation after one that had it.
        func vanished(_ id: String) -> Int { all.drop { !$0.ids.contains(id) }.count { !$0.ids.contains(id) } }
    }

    @MainActor
    private static func withAppArea(_ label: String, _ body: @MainActor (DataAreaSandbox, any DataArea) async throws -> Void) async throws {
        let sandbox = try DataAreaSandbox(label)
        defer { sandbox.finish() }
        let area = try ConvArea.iCloudArea(sandbox, downloads: DataAreaNotes<String>())
        let root = area.conversationsURL
        let originalSource = FDConvSession.packageRootSource
        let originalPrepare = ConversationManager.prepareDataAreaAtLaunch
        let originalScanner = ConversationManager.makePackageScanner
        let originalAutoCreate = ConversationSelectionView.autoCreatesInitialConversationWhenEmpty
        let originalGuide = ConversationManager.shouldShowGuideMessage
        ConversationSelectionView.autoCreatesInitialConversationWhenEmpty = false
        ConversationManager.shouldShowGuideMessage = false
        FDConvSession.packageRootSource = .init(resolve: { root }, state: { .ready(root) })
        ConversationManager.prepareDataAreaAtLaunch = {}
        await ConversationManager.shared.files.resetAndStopReconciler()
        ConversationManager.shared.scanAll()
        defer {
            ConversationManager.prepareDataAreaAtLaunch = originalPrepare
            ConversationManager.makePackageScanner = originalScanner
            FDConvSession.packageRootSource = originalSource
            ConversationManager.shared.files.activeReconciler?.stopAndWait()
            ConversationManager.shared.files.reset()
            ChatSelection.shared.select(.none)
            ConversationManager.shouldShowGuideMessage = originalGuide
            ConversationSelectionView.autoCreatesInitialConversationWhenEmpty = originalAutoCreate
            ConversationManager.shared.scanAll()
        }
        try await body(sandbox, area)
        await ConversationManager.shared.files.resetAndStopReconciler()
    }

    private static func disk(_ area: any DataArea) -> DataAreaDiscovery {
        LocalDirectoryPackageScanner.scanDirectories(conversationsURL: area.conversationsURL, deletedURL: area.deletedURL)
    }

    @MainActor
    private static func launch(_ scanner: FakeScanner) async {
        ConversationManager.makePackageScanner = { _ in scanner }
        ConversationManager.listConversationFilesAtLaunch()
        await ConversationManager.shared.conversationFilesListed()
        await settle()
    }

    /// Lets the reconciler finish and the main thread take what it published.
    @MainActor
    private static func settle(_ id: String? = nil) async {
        if let id { try? await DataAreaQueue.conversation(id).perform {} }
        await ConversationManager.shared.files.activeReconciler?.drain()
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
    }

    @MainActor
    private static func push(_ listing: DataAreaDiscovery, times: Int = 2, to scanner: FakeScanner) async {
        for _ in 0 ..< times {
            scanner.push(listing)
            await settle()
        }
    }

    @MainActor
    private static func say(_ text: String, role: Message.Role = .user, in id: String) async {
        let session = ConversationSessionManager.shared.session(for: id)
        await session.waitUntilOpen()
        session.appendNewMessage(role: role) { $0.update(\.document, to: text) }
        session.save()
        session.notifyMessagesDidChange()
    }

    @MainActor
    private static func close(_ id: String) async {
        ConversationDataAreaSessionTests.close(id)
        await settle(id)
    }

    @discardableResult
    private static func write(_ title: String, id: String = F.newId(), ms: Int64 = F.creationMs, area: any DataArea) throws -> (id: String, package: URL, path: String) {
        let package = try ConversationIndexTests.writeConversation(
            id: id, title: title, messages: [("u1", "user", "question"), ("a1", "assistant", "answer")], creationMs: ms, root: area.conversationsURL,
        )
        return (id, package, try #require(FDConvStore.relativePath(ofPackage: package, root: area.conversationsURL)))
    }

    private static func withReconciler(
        _ label: String, _ body: (any DataArea, ConversationIndex, ConversationIndexReconciler) async throws -> Void,
    ) async throws {
        try await DataAreaSandbox.withAsync(label) { sandbox in
            let area = try ConvArea.iCloudArea(sandbox, downloads: DataAreaNotes<String>())
            let index = try ConversationIndex(fileURL: ConversationIndex.defaultFileURL(for: area), rootIdentity: area.identity)
            let reconciler = ConversationIndexReconciler(area: area, index: index, scanner: FakeScanner())
            defer {
                reconciler.stopAndWait()
                index.close()
            }
            try await body(area, index, reconciler)
        }
    }

    // MARK: Conversations Made Here

    @Test @MainActor
    func `a new conversation is in every published list through stale listings, messages and titles, until it is really deleted`() async throws {
        try await Self.withAppArea("lag-create") { _, area in
            let manager = ConversationManager.shared
            let old = try Self.write("Older", area: area)
            let stale = Self.disk(area)
            let scanner = FakeScanner(stale)
            await Self.launch(scanner)

            let id = manager.createNewConversation(autoSelect: true).id
            let emissions = Emissions()
            await Self.push(stale, to: scanner)
            await Self.settle(id)
            await Self.push(stale, to: scanner)
            await Self.say("first message", in: id)
            await Self.push(stale, to: scanner)
            await Self.say("a reply", role: .assistant, in: id)
            manager.editConversation(identifier: id) { $0.update(\.title, to: "Automatic Title") }
            await Self.push(stale, to: scanner)
            await Self.settle(id)
            await Self.push(stale, to: scanner)
            manager.editConversation(identifier: id) { $0.update(\.icon, to: ConversationIcon.data(emoji: "🚀")) }
            await Self.settle(id)
            await Self.push(stale, times: 5, to: scanner)

            #expect(emissions.all.count > 1)
            #expect(emissions.missing(id) == 0, "missing in \(emissions.missing(id)) of \(emissions.all.count) lists")
            #expect(emissions.missing(old.id) == 0)
            #expect(emissions.all.allSatisfy { $0.selected == id }, "the open conversation stays open")
            #expect(manager.conversation(identifier: id)?.title == "Automatic Title")
            #expect(!manager.isConversationDownloading(id))

            // iCloud's listing catches up: nothing changes on screen.
            await Self.push(Self.disk(area), to: scanner)
            #expect(emissions.missing(id) == 0)
            #expect(manager.files.activeReconciler?.isAwaitingListing(packagePath: try #require(manager.packageRelativePath(for: id))) == false)

            // Deleted on another device: the file is gone, and so is the row.
            await Self.close(id)
            let path = try #require(manager.packageRelativePath(for: id))
            try DataAreaFiles.remove(area.conversationsURL.appendingPathComponent(path, isDirectory: true))
            await Self.push(stale, times: 1, to: scanner)
            #expect(manager.conversations.value[id] == nil, "a real deletion takes one listing")
            #expect(manager.conversations.value[old.id] != nil)
        }
    }

    enum Creation: String, CaseIterable, Sendable { case plusButton, pullToCreate, template, duplicate, compressed }

    @Test(arguments: Creation.allCases) @MainActor
    func `every way to make a conversation keeps it in every published list`(_ creation: Creation) async throws {
        try await Self.withAppArea("lag-\(creation.rawValue)") { _, area in
            let manager = ConversationManager.shared
            let old = try Self.write("Older", area: area)
            let stale = Self.disk(area)
            let scanner = FakeScanner(stale)
            await Self.launch(scanner)

            let id: String
            switch creation {
            case .plusButton:
                id = manager.createNewConversation().id
            case .pullToCreate:
                id = manager.createNewConversation(autoSelect: true).id
            case .template:
                id = ChatTemplateManager.shared.createConversationFromTemplate(
                    ChatTemplate(name: "Template", avatar: ConversationIcon.data(emoji: "🧪"), prompt: "Be concise.", inheritApplicationPrompt: true),
                )
            case .duplicate:
                id = try #require(manager.duplicateConversation(identifier: old.id))
            case .compressed:
                id = manager.createNewConversation {
                    $0.update(\.title, to: "Older")
                    $0.update(\.shouldAutoRename, to: true)
                }.id
                ConversationSessionManager.shared.session(for: id).appendNewMessage(role: .hint) { $0.update(\.document, to: "hint") }
            }
            ChatSelection.shared.select(id)
            let emissions = Emissions()
            // Before the file is written, right after, and once everything settled.
            scanner.push(stale)
            await Self.push(stale, to: scanner)
            await Self.settle(id)
            await Self.push(stale, to: scanner)
            await Self.say("first message", in: id)
            await Self.settle(id)
            await Self.push(stale, times: 3, to: scanner)
            await Self.push(Self.disk(area), to: scanner)

            #expect(emissions.missing(id) == 0, "missing in \(emissions.missing(id)) of \(emissions.all.count) lists")
            #expect(emissions.all.allSatisfy { $0.selected == id })
            #expect(try manager.files.activeIndex?.entry(id: id)?.jsonlSize ?? -1 > 0)
            await Self.close(id)
        }
    }

    @Test @MainActor
    func `a conversation made while the launch still lists survives the first listings`() async throws {
        try await Self.withAppArea("lag-opening") { _, area in
            let manager = ConversationManager.shared
            try Self.write("Older", area: area)
            let stale = Self.disk(area)
            let scanner = FakeScanner(stale)
            ConversationManager.makePackageScanner = { _ in scanner }
            ConversationManager.listConversationFilesAtLaunch()
            let id = manager.createNewConversation(autoSelect: true).id
            let emissions = Emissions()
            await manager.conversationFilesListed()
            await Self.settle(id)
            await Self.push(stale, times: 4, to: scanner)
            #expect(emissions.missing(id) == 0)
            #expect(emissions.all.allSatisfy { $0.selected == id })
            await Self.close(id)
        }
    }

    @Test(arguments: [false, true]) @MainActor
    func `a relaunch with a stale listing keeps the conversation, with the index or without it`(_ losesIndex: Bool) async throws {
        try await Self.withAppArea("lag-relaunch") { _, area in
            let manager = ConversationManager.shared
            let old = try Self.write("Older", area: area)
            let stale = Self.disk(area)
            await Self.launch(FakeScanner(stale))
            let id = manager.createNewConversation { $0.update(\.title, to: "Made Here") }.id
            await Self.say("first message", in: id)
            await Self.close(id)

            await manager.files.resetAndStopReconciler()
            if losesIndex { try FileManager.default.removeItem(at: ConversationIndex.defaultFileURL(for: area)) }
            let scanner = FakeScanner(stale)
            ConversationManager.makePackageScanner = { _ in scanner }
            ConversationManager.listConversationFilesAtLaunch()
            await manager.conversationFilesListed()
            let emissions = Emissions()
            await Self.settle()
            await Self.push(stale, times: 4, to: scanner)
            #expect(emissions.missing(id) == 0)
            // Without an index the first list has the newest month only; the older ones join it and stay.
            if !losesIndex { #expect(emissions.missing(old.id) == 0) }
            #expect(emissions.vanished(old.id) == 0)
            #expect(manager.conversationExists(old.id))
            #expect(manager.conversation(identifier: id)?.title == "Made Here")
        }
    }

    // MARK: Switching Data Areas

    @Test @MainActor
    func `a switch of data areas publishes no list without the conversations on disk`() async throws {
        try await Self.withAppArea("lag-switch") { _, area in
            let manager = ConversationManager.shared
            let older = try Self.write("Months Ago", ms: F.creationMs - 90 * 86_400_000, area: area)
            let newer = try Self.write("Newest", area: area)
            await Self.launch(FakeScanner(Self.disk(area)))
            let emissions = Emissions()

            // An index of an earlier use of the data area, a conversation merged into it since, and a listing with neither.
            let merged = try Self.write("Merged", ms: F.creationMs + 1000, area: area)
            for removesIndex in [false, true] {
                let scanner = FakeScanner()
                ConversationManager.makePackageScanner = { _ in scanner }
                await manager.files.resetAndStopReconciler(holdingList: true)
                manager.scanAll()
                if removesIndex { try FileManager.default.removeItem(at: ConversationIndex.defaultFileURL(for: area)) }
                await ConversationManager.switchDataArea(to: area)
                for id in [older.id, newer.id, merged.id] {
                    #expect(manager.conversationExists(id), "the open conversation can be selected again right after the switch")
                }
                await Self.settle()
                await Self.push(DataAreaDiscovery(), to: scanner)
                #expect(manager.conversations.value[merged.id] != nil)
            }
            #expect(emissions.missing(older.id) == 0 && emissions.missing(newer.id) == 0)
        }
    }

    // MARK: Placeholders

    @Test @MainActor
    func `the selection follows a placeholder to its real id in the same published list`() async throws {
        try await Self.withAppArea("lag-placeholder") { _, area in
            let id = F.newId()
            let package = ConversationPackage.packageURL(root: area.conversationsURL, conversationId: id, creationMilliseconds: F.creationMs)
            let placeholder = try F.placeholder(for: package)
            let scanner = FakeScanner(Self.disk(area))
            await Self.launch(scanner)
            let path = try #require(FDConvStore.relativePath(ofPackage: package, root: area.conversationsURL))
            let pendingId = ConversationIndex.placeholderId(forPackagePath: path)
            ChatSelection.shared.select(pendingId)
            let emissions = Emissions()
            try Self.write("Arrived", id: id, area: area)
            try FileManager.default.removeItem(at: placeholder)
            await Self.push(Self.disk(area), to: scanner)
            #expect(ChatSelection.shared.latestSelection.identifier == id)
            #expect(emissions.all.allSatisfy { $0.selected.map($0.ids.contains) == true }, "the open conversation is in every list")
            await Self.close(id)
        }
    }

    // MARK: What the Disk Says

    @Test
    func `a listing without a package drops its row only when the disk has none`() async throws {
        try await Self.withReconciler("lag-disk") { area, index, reconciler in
            let kept = try Self.write("Kept", area: area)
            let evicted = try Self.write("Evicted", ms: F.creationMs + 1000, area: area)
            let deleted = try Self.write("Deleted", ms: F.creationMs + 2000, area: area)
            let marked = try Self.write("Marked", ms: F.creationMs + 3000, area: area)
            reconciler.reconcile(discovery: Self.disk(area))
            let row = try #require(try index.entry(id: kept.id))

            try DataAreaFiles.remove(evicted.package)
            try F.placeholder(for: evicted.package)
            try DataAreaFiles.remove(deleted.package)
            try ConversationDeletion.writeMarker(at: ConversationDeletion.markerURL(root: area.conversationsURL, conversationId: marked.id), deletedAt: .max)
            let stats = reconciler.reconcile(discovery: DataAreaDiscovery())

            #expect(try index.entry(id: kept.id) == row, "on disk: untouched")
            #expect(try index.searchFullText("answer").contains { $0.conversationId == kept.id })
            let evictedRow = try #require(try index.entry(id: evicted.id))
            #expect(!evictedRow.isDownloaded && evictedRow.title == "Evicted", "evicted: stays as not downloaded, with its title")
            #expect(try index.entry(id: deleted.id) == nil, "gone from the disk")
            #expect(try index.entry(id: marked.id) == nil, "deletion marker")
            #expect(stats.removedCount == 2)
        }
    }

    @Test
    func `a stale listing does not take a row back to not downloaded or to older content`() async throws {
        try await Self.withReconciler("lag-downgrade") { area, index, reconciler in
            let item = try Self.write("New Title", area: area)
            reconciler.reconcile(discovery: Self.disk(area))
            let row = try #require(try index.entry(id: item.id))
            for (isDownloaded, size, mtime) in [(false, Int64(-1), Int64(-1)), (true, 10, 1000)] {
                let old = DataAreaPackageSnapshot(relativePath: item.path, packageURL: item.package, isDownloaded: isDownloaded, jsonlSize: size, jsonlMtimeMs: mtime)
                let stats = reconciler.reconcile(discovery: DataAreaDiscovery(packages: [old]))
                #expect(try index.entry(id: item.id) == row)
                #expect(stats.parsedCount == 0 && !stats.changed)
            }
            // A real eviction, with the listing saying so too.
            try DataAreaFiles.remove(item.package)
            try F.placeholder(for: item.package)
            reconciler.reconcile(discovery: Self.disk(area))
            #expect(try index.entry(id: item.id)?.isDownloaded == false)
            #expect(try index.entry(id: item.id)?.title == "New Title")
        }
    }

    @Test
    func `a disk that cannot be read or a missing container keeps every row`() async throws {
        try await Self.withReconciler("lag-error") { area, index, reconciler in
            let item = try Self.write("Unreadable Now", area: area)
            reconciler.reconcile(discovery: Self.disk(area))
            let row = try #require(try index.entry(id: item.id))
            let manager = FileManager.default

            let day = item.package.deletingLastPathComponent()
            try manager.setAttributes([.posixPermissions: 0], ofItemAtPath: day.path)
            defer { try? manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: day.path) }
            guard case .unknown = ConversationListingCheck(area: area).presence(of: item.path) else {
                Issue.record("the folder must not be readable")
                return
            }
            let notDownloaded = DataAreaPackageSnapshot(relativePath: item.path, packageURL: item.package, isDownloaded: false, jsonlSize: -1, jsonlMtimeMs: -1)
            reconciler.reconcile(discovery: DataAreaDiscovery())
            #expect(try index.entry(id: item.id) == row)
            reconciler.reconcile(discovery: DataAreaDiscovery(packages: [notDownloaded]))
            #expect(try index.entry(id: item.id) == row)
            try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: day.path)

            let container = area.rootURL.deletingLastPathComponent()
            let aside = container.appendingPathExtension("aside")
            try manager.moveItem(at: container, to: aside)
            reconciler.reconcile(discovery: DataAreaDiscovery())
            #expect(try index.entry(id: item.id) == row)
            try manager.moveItem(at: aside, to: container)
        }
    }

    @Test
    func `a package that leaves the disk after the listing is dropped without another listing`() async throws {
        try await Self.withReconciler("lag-late") { area, index, reconciler in
            let item = try Self.write("Deleted Elsewhere", area: area)
            reconciler.reconcile(discovery: Self.disk(area))
            reconciler.reconcile(discovery: DataAreaDiscovery())
            #expect(try index.entry(id: item.id) != nil)
            try DataAreaFiles.remove(item.package)
            try await ConvTest.waitUntil(timeout: .seconds(20)) { (try? index.entry(id: item.id)) == .some(nil) }
            #expect(try index.entry(id: item.id) == nil)
        }
    }

    @Test
    func `a conversation made here and not written yet stays until it is listed or deleted`() async throws {
        try await Self.withReconciler("lag-unwritten") { area, index, reconciler in
            let id = F.newId()
            let path = ConversationPackage.relativePath(conversationId: id, creationMilliseconds: F.creationMs)
            reconciler.noteCreatedHere(id: id, packagePath: path)
            try index.upsert(ConversationIndexEntry(id: id, packagePath: path, createdMs: F.creationMs, isDownloaded: true))
            reconciler.reconcile(discovery: DataAreaDiscovery())
            reconciler.reconcilePackage(at: area.conversationsURL.appendingPathComponent(path, isDirectory: true))
            await reconciler.drain()
            #expect(try index.entry(id: id) != nil)
            // Deleted on another device before this one's listing had it.
            try ConversationDeletion.writeMarker(at: ConversationDeletion.markerURL(root: area.conversationsURL, conversationId: id), deletedAt: .max)
            reconciler.reconcile(discovery: DataAreaDiscovery())
            #expect(try index.entry(id: id) == nil)
        }
    }

    /// A damaged index found while the list is shown is rebuilt month by month; the months must not be published alone.
    @Test
    func `a rebuild while the list is shown publishes it only whole`() async throws {
        try await Self.withReconciler("lag-rebuild") { area, _, reconciler in
            let items = try (0 ..< 4).map { try Self.write("Month \($0)", ms: F.creationMs - Int64($0) * 40 * 86_400_000, area: area) }
            let published = DataAreaNotes<Set<String>>()
            reconciler.start(initialFullBuild: false, onChange: { entries, _, _ in published.add(Set(entries.map(\.id))) })
            await reconciler.drain()
            await reconciler.drain()
            reconciler.reconcile(discovery: Self.disk(area), progressive: true)
            #expect(!published.all.isEmpty)
            #expect(published.all.allSatisfy { $0 == Set(items.map(\.id)) })
        }
    }
}
