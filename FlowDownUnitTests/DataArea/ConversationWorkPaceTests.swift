@testable import ChatClientKit
import Combine
@preconcurrency @testable import FlowDown
import Foundation
import KWWKAI
import OrderedCollections
import os
@testable import Storage
import Testing
import UIKit

/// How often a conversation is searched for, a download is looked at and a file is read again.
@Suite(.serialized, .globalAppState)
struct ConversationWorkPaceTests {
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

    // MARK: The App's Data Area, for 3 and 5

    /// A data area of its own as the app's, with its index running; the listing is handed over by hand (`FakeScanner`),
    /// so what is counted comes from the conversation itself.
    @MainActor
    static func withAppArea(_ label: String, _ body: @MainActor (any DataArea, Conv.FakeScanner) async throws -> Void) async throws {
        let sandbox = try DataAreaSandbox(label)
        defer { sandbox.finish() }
        let area = try ConvArea.iCloudArea(sandbox, downloads: DataAreaNotes<String>())
        let root = area.conversationsURL
        let scanner = Conv.FakeScanner()
        let originalSource = FDConvSession.packageRootSource
        let originalPrepare = ConversationManager.prepareDataAreaAtLaunch
        let originalScanner = ConversationManager.makePackageScanner
        let originalProbe = DataAreaFiles.accessProbe
        let originalAutoCreate = ConversationSelectionView.autoCreatesInitialConversationWhenEmpty
        ConversationSelectionView.autoCreatesInitialConversationWhenEmpty = false
        FDConvSession.packageRootSource = .init(resolve: { root }, state: { .ready(root) })
        ConversationManager.prepareDataAreaAtLaunch = {}
        ConversationManager.makePackageScanner = { _ in scanner }
        ChatSelection.shared.select(.none)
        await ConversationManager.shared.files.resetAndStopReconciler()
        defer {
            DataAreaFiles.accessProbe = originalProbe
            ConversationManager.prepareDataAreaAtLaunch = originalPrepare
            ConversationManager.makePackageScanner = originalScanner
            FDConvSession.packageRootSource = originalSource
            ConversationManager.shared.files.reset()
            ChatSelection.shared.select(.none)
            ConversationSelectionView.autoCreatesInitialConversationWhenEmpty = originalAutoCreate
            ConversationManager.shared.scanAll()
        }
        try await body(area, scanner)
        await ConversationManager.shared.files.resetAndStopReconciler()
    }

    static func disk(_ area: any DataArea) -> DataAreaDiscovery {
        LocalDirectoryPackageScanner.scanDirectories(conversationsURL: area.conversationsURL, deletedURL: area.deletedURL)
    }

    /// The launch with what is on disk; returns once `count` conversations are listed.
    @MainActor
    static func launch(_ area: any DataArea, _ scanner: Conv.FakeScanner, listing count: Int) async throws {
        scanner.push(disk(area))
        ConversationManager.listConversationFilesAtLaunch()
        await ConversationManager.shared.conversationFilesListed()
        try await ConvTest.waitUntil(timeout: .seconds(20)) { ConversationManager.shared.conversations.value.count == count }
    }

    /// The label of the queue the caller runs on.
    static func queueLabel() -> String { String(cString: __dispatch_queue_get_label(nil)) }

    // MARK: The Endless Search

    /// When each conversation was searched for, in seconds after the deletion.
    struct Searches: Sendable {
        var marked: [Double] = []
        var unmarked: [Double] = []
        var kept: [Double] = []
        var seconds: Double = 0
        var stillListed = 0
        var markerIsThere = false
    }

    @MainActor private static var searching: Task<Searches, Swift.Error>?

    /// Measured once for the three tests below.
    @MainActor
    static func searches() async throws -> Searches {
        if let searching { return try await searching.value }
        let task = Task { @MainActor in try await measureSearches() }
        searching = task
        return try await task.value
    }

    /// Three open conversations. One is deleted on another device (its deletion marker arrives and its package goes), one
    /// package goes without a marker, one stays. For about a minute (the waits between two looks are private constants)
    /// every search through the whole folder is noted: a search that does not find its conversation reads the header of
    /// the one package the person renamed (`FDConvStore.PackageListing.idsOfRenamed`), on the conversation's own queue.
    @MainActor
    private static func measureSearches() async throws -> Searches {
        var result = Searches()
        try await withAppArea("search") { area, scanner in
            let manager = ConversationManager.shared
            let root = area.conversationsURL
            let (marked, unmarked, kept) = (F.newId(), F.newId(), F.newId())
            var packages: [String: URL] = [:]
            for (number, id) in [marked, unmarked, kept].enumerated() {
                packages[id] = try IncrementalConversationListTests.write(id, title: "Open \(number)", ms: F.creationMs + Int64(number) * 1000, root: root)
            }
            let renamedName = "My trip notes"
            let other = try IncrementalConversationListTests.write(title: "Renamed", ms: F.creationMs + 9000, root: root)
            try FileManager.default.moveItem(at: other, to: Safety.renamed(other, renamedName))
            try await launch(area, scanner, listing: 4)

            var engines: [String: FDConvSession] = [:]
            for id in [marked, unmarked, kept] {
                let session = ConversationSessionManager.shared.session(for: id)
                await session.waitUntilOpen()
                let engine = try #require(session.engine)
                #expect(engine.openError == nil && !session.messages.isEmpty)
                engines[id] = engine
            }
            for id in [marked, unmarked, kept] { try await Sessions.settle(id) }

            let started = Date()
            let found = DataAreaNotes<(queue: String, at: Double)>()
            DataAreaFiles.accessProbe = { url in
                guard url.path.contains(renamedName) else { return }
                found.add((Self.queueLabel(), Date().timeIntervalSince(started)))
            }
            // As iCloud brings it: the marker of the one, then both packages gone, then the listing without them.
            let marker = ConversationDeletion.markerURL(root: root, conversationId: marked)
            let now = ConversationTimestamp.milliseconds(of: started)
            try await ConvTest.runOffMain { _ = try ConversationDeletion.writeMarker(at: marker, deletedAt: now) }
            for id in [marked, unmarked] { try await Safety.deleteCoordinated(try #require(packages[id])) }
            scanner.push(disk(area))
            let (first, second) = (try #require(engines[marked]), try #require(engines[unmarked]))
            try await ConvTest.waitUntil(timeout: .seconds(20)) { Safety.isMissing(first) && Safety.isMissing(second) }

            let left = 58 - Date().timeIntervalSince(started)
            if left > 0 { try await Task.sleep(for: .seconds(left)) }
            DataAreaFiles.accessProbe = nil
            result.seconds = Date().timeIntervalSince(started)
            let noted = found.all
            func times(_ id: String) -> [Double] { noted.filter { $0.queue == "wiki.qaq.flowdown.conversation.\(id)" }.map(\.at) }
            result.marked = times(marked)
            result.unmarked = times(unmarked)
            result.kept = times(kept)
            result.stillListed = [marked, unmarked].count { manager.conversations.value[$0] != nil }
            result.markerIsThere = F.exists(marker)
            note("searches in \(Int(result.seconds)) s: deleted with a marker \(rounded(result.marked)), gone without a marker \(rounded(result.unmarked)), still there \(rounded(result.kept)); of the two gone \(result.stillListed) still in the list; marker there: \(result.markerIsThere); every queue: \(Dictionary(grouping: noted, by: \.queue).mapValues(\.count))")
            for id in [marked, unmarked, kept] { Sessions.close(id) }
        }
        return result
    }

    @Test @MainActor
    func `a conversation deleted on another device is not searched for any more`() async throws {
        let searches = try await Self.searches()
        #expect(searches.markerIsThere && searches.stillListed == 0, "the app has the deletion marker and took the conversation off its list")
        let late = searches.marked.filter { $0 > 20 }
        #expect(late.isEmpty, "\(searches.marked.count) searches through the whole folder in \(Int(searches.seconds)) s, \(late.count) of them later than 20 s, at \(Self.rounded(searches.marked))")
    }

    @Test @MainActor
    func `a conversation whose file is gone is searched for less and less often`() async throws {
        let searches = try await Self.searches()
        #expect(searches.stillListed == 0, "the app took the conversation off its list")
        let late = searches.unmarked.filter { $0 > 20 }
        #expect(late.count <= 1, "\(searches.unmarked.count) searches through the whole folder in \(Int(searches.seconds)) s, \(late.count) of them later than 20 s, at \(Self.rounded(searches.unmarked))")
    }

    @Test @MainActor
    func `control: an open conversation whose file is there is never searched for`() async throws {
        let searches = try await Self.searches()
        #expect(searches.kept.isEmpty, "searched for at \(Self.rounded(searches.kept))")
    }

    @Test @MainActor
    func `an open conversation deleted on another device opens again when it comes back`() async throws {
        try await Self.withAppArea("comeback") { area, scanner in
            let root = area.conversationsURL
            let id = F.newId()
            let package = try IncrementalConversationListTests.write(id, title: "Open", ms: F.creationMs, root: root)
            try await Self.launch(area, scanner, listing: 1)
            let session = ConversationSessionManager.shared.session(for: id)
            await session.waitUntilOpen()
            try await Sessions.settle(id)
            let engine = try #require(session.engine)
            let marker = ConversationDeletion.markerURL(root: root, conversationId: id)
            try await ConvTest.runOffMain { _ = try ConversationDeletion.writeMarker(at: marker, deletedAt: F.creationMs + 5000) }
            try await Safety.deleteCoordinated(package)
            scanner.push(Self.disk(area))
            try await ConvTest.waitUntil(timeout: .seconds(60)) { engine.openError as? FDConvStore.StoreError == .conversationDeleted(id.lowercased()) }

            try await ConvTest.runOffMain { try DataAreaFiles.remove(marker) }
            _ = try IncrementalConversationListTests.write(id, title: "Open", ms: F.creationMs, root: root)
            scanner.push(Self.disk(area))
            try await ConvTest.waitUntil(timeout: .seconds(60)) { session.engine.map { $0 !== engine && $0.openError == nil } ?? false }
            #expect(!session.messages.isEmpty)
            Sessions.close(id)
        }
    }

    // MARK: Writes Taken Together

    enum End: CaseIterable, Sendable { case drain, stop }

    @Test(arguments: End.allCases) @MainActor
    func `each write taken together with others is reported exactly once`(end: End) async throws {
        let sandbox = try DataAreaSandbox("joined-writes")
        defer { sandbox.finish() }
        let area = try ConvArea.iCloudArea(sandbox, downloads: DataAreaNotes<String>())
        let package = try Conv.writeConversation(id: F.newId(), title: "Here", messages: [("u", "user", "question")], creationMs: F.creationMs, root: area.conversationsURL)
        let index = try ConversationIndex(fileURL: ConversationIndex.defaultFileURL(for: area), rootIdentity: area.identity)
        defer { index.close() }
        let reconciler = ConversationIndexReconciler(area: area, index: index, scanner: Conv.FakeScanner(Self.disk(area)))
        let reported = OSAllocatedUnfairLock<[Int: Int]>(initialState: [:])
        func write(_ number: Int) {
            reconciler.refreshAfterOwnWrite(at: package) { reported.withLock { $0[number, default: 0] += 1 } }
        }
        func times(_ count: Int) -> [Int: Int] { Dictionary(uniqueKeysWithValues: (0 ..< count).map { ($0, 1) }) }

        for number in 0 ..< 5 { write(number) }
        switch end {
        case .drain:
            await reconciler.drain()
            #expect(reported.withLock { $0 } == times(5))
            // Taken by the timer the writes before it started: that has run too then.
            write(5)
            try await ConvTest.waitUntil(timeout: .seconds(60)) { reported.withLock { $0[5] != nil } }
            await reconciler.drain()
        case .stop:
            reconciler.stop()
            write(5)
            await reconciler.stopAndWaitAsync()
        }
        #expect(reported.withLock { $0 } == times(6))
        await reconciler.stopAndWaitAsync()
        #expect(reported.withLock { $0 } == times(6))
    }

    // MARK: A Download Longer Than 30 Seconds

    /// iCloud reports the package as downloading from `begin()` on, and it never arrives.
    final class LongDownload: UbiquitousDownloading, @unchecked Sendable {
        private let lock = NSLock()
        private var looked = 0
        private var active = false
        func begin() { lock.withLock { active = true } }
        var looks: Int { lock.withLock { looked } }
        func startDownloading(_: URL) throws {}
        func downloadStatus(of _: URL) -> UbiquitousDownloadStatus {
            lock.withLock {
                looked += 1
                return UbiquitousDownloadStatus(item: .notDownloaded, isDownloading: active)
            }
        }
    }

    enum Asked: String, CaseIterable, Sendable { case opened, background }

    static func ask(_ requester: ConversationDownloadRequester, _ package: URL, _ asked: Asked) {
        switch asked {
        case .opened: _ = requester.requestOpened(package, conversationId: "open")
        case .background: requester.enqueueBackground([package])
        }
        requester.waitUntilIdle()
    }

    /// Runs the requester on the driven clock for `seconds`, waking it when `scheduleTickIfNeeded` would (its next wakeup,
    /// 0.05 s from now at the earliest). An open conversation asks again every 10 s, as `FDConvSession.waitForDownload` does.
    static func ticks(_ requester: ConversationDownloadRequester, _ clock: Requests.Clock, _ package: URL, _ asked: Asked, seconds: TimeInterval) -> Int {
        let end = clock.now.addingTimeInterval(seconds)
        var lastAsked = clock.now
        var count = 0
        while let wakeup = requester.nextWakeupDate() {
            let delay = max(0.05, wakeup.timeIntervalSince(clock.now))
            guard clock.now.addingTimeInterval(delay) <= end else { break }
            clock.advance(delay)
            if asked == .opened, clock.now.timeIntervalSince(lastAsked) >= 10 {
                lastAsked = clock.now
                _ = requester.requestOpened(package, conversationId: "open")
            }
            requester.tick()
            count += 1
        }
        clock.advance(max(0, end.timeIntervalSince(clock.now)))
        return count
    }

    @Test(arguments: Asked.allCases)
    func `a download that runs for more than half a minute is looked at again in a few seconds, not at once`(asked: Asked) throws {
        let (downloads, clock) = (LongDownload(), Requests.Clock())
        let requester = ConversationDownloadRequester(downloads: downloads, now: { clock.now }, autoTick: false, label: "wakeup.\(UUID().uuidString)")
        let package = Requests.packages(1)[0]
        Self.ask(requester, package, asked)
        downloads.begin()

        // Control: 10 s into the download, the next look is `tickInterval` away.
        clock.advance(10)
        requester.tick()
        let early = try #require(requester.nextWakeupDate()).timeIntervalSince(clock.now)
        #expect(early == requester.configuration.tickInterval, "control, after 10 s: the next wakeup is \(early) s away")

        clock.advance(21)
        requester.tick()
        let late = try #require(requester.nextWakeupDate()).timeIntervalSince(clock.now)
        Self.note("\(asked.rawValue): next wakeup after 10 s of downloading \(early) s away, after 31 s \(late) s away")
        #expect(late >= requester.configuration.tickInterval, "after 31 s of downloading the next wakeup is \(late) s away (negative: in the past)")
    }

    @Test(arguments: Asked.allCases)
    func `a two minute download is looked at every few seconds, not twenty times a second`(asked: Asked) {
        let (downloads, clock) = (LongDownload(), Requests.Clock())
        let requester = ConversationDownloadRequester(downloads: downloads, now: { clock.now }, autoTick: false, label: "driven.\(UUID().uuidString)")
        let package = Requests.packages(1)[0]
        Self.ask(requester, package, asked)
        downloads.begin()
        let first = Self.ticks(requester, clock, package, asked, seconds: 29.9)
        let rest = Self.ticks(requester, clock, package, asked, seconds: 90)
        Self.note("\(asked.rawValue), driven clock: \(first) ticks in the first 30 s, \(rest) in the next 90 s, \(downloads.looks) looks at iCloud's state")
        #expect(first <= 6, "control, the first 30 s: \(first) ticks")
        #expect(rest <= 20, "in the next 90 s: \(rest) ticks, \(downloads.looks) looks at iCloud's state in all")
    }

    /// Every package asked for is downloading from then on, and none arrives.
    final class StuckDownloads: UbiquitousDownloading, @unchecked Sendable {
        private let lock = NSLock()
        private var asked: [URL] = []
        func startDownloading(_ url: URL) throws { lock.withLock { asked.append(url) } }
        func downloadStatus(of url: URL) -> UbiquitousDownloadStatus {
            UbiquitousDownloadStatus(item: .notDownloaded, isDownloading: all.contains(url))
        }

        var all: [URL] { lock.withLock { asked } }
    }

    @Test
    func `downloads that never end do not keep the other conversations waiting for ever`() throws {
        let (downloads, clock) = (StuckDownloads(), Requests.Clock())
        let requester = ConversationDownloadRequester(downloads: downloads, now: { clock.now }, autoTick: false, label: "stuck.\(UUID().uuidString)")
        let places = requester.configuration.maxBackground
        let packages = Requests.packages(places + 1)
        requester.enqueueBackground(packages)
        requester.waitUntilIdle()
        #expect(Set(downloads.all) == Set(packages.prefix(places)), "control: every place is taken")
        _ = Self.ticks(requester, clock, packages[0], .background, seconds: 300)
        #expect(downloads.all.count == places, "control: a slow download keeps its place for five minutes")
        _ = Self.ticks(requester, clock, packages[0], .background, seconds: 400)
        #expect(downloads.all.contains(packages[places]), "after eleven minutes the last one was never asked for")
    }

    /// The requester's own timer, in real time. Its clock runs as the real one does and is put 31 s forward once.
    @Test
    func `the requester's own timer stays quiet between two looks at a long download`() async throws {
        let downloads = LongDownload()
        let ahead = Requests.Clock()
        let (base, started) = (ahead.now, Date())
        let requester = ConversationDownloadRequester(
            downloads: downloads, now: { ahead.now.addingTimeInterval(Date().timeIntervalSince(started)) }, autoTick: true, label: "timer.\(UUID().uuidString)",
        )
        let package = Requests.packages(1)[0]
        Self.ask(requester, package, .background)
        downloads.begin()
        requester.tick()
        let before = downloads.looks
        try await Task.sleep(for: .seconds(3))
        let early = downloads.looks - before

        ahead.advance(31)
        requester.tick()
        let after = downloads.looks
        try await Task.sleep(for: .seconds(3))
        let late = downloads.looks - after
        Self.note("own timer: \(early) looks in 3 s at the start of the download, \(late) in 3 s after \(Int(ahead.now.timeIntervalSince(base))) s of it")
        #expect(early <= 1, "control, at the start of the download: \(early) looks in 3 s")
        #expect(late <= 1, "after 31 s of downloading: \(late) looks in 3 s")
        withExtendedLifetime(requester) {}
    }

    // MARK: Every Saved Step Reads the Whole Conversation

    /// Every coordinated access to one conversation's jsonl: the queue it ran on and the size of the file then.
    final class Accesses: @unchecked Sendable {
        private let notes = DataAreaNotes<(queue: String, bytes: Int)>()
        func watch(_ package: URL) {
            let name = package.lastPathComponent
            DataAreaFiles.accessProbe = { [notes] url in
                guard url.path.contains(name), url.lastPathComponent == ConversationFileFormat.jsonlFileName else { return }
                let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
                notes.add((ConversationWorkPaceTests.queueLabel(), size))
            }
        }

        var all: [(queue: String, bytes: Int)] { notes.all }
        /// Reads by the index: it only ever reads the file, whole.
        var index: [(queue: String, bytes: Int)] { all.filter { $0.queue.hasPrefix("wiki.qaq.flowdown.index.") } }
    }

    struct LongConversation {
        let id: String
        let package: URL
        let engine: FDConvSession
        let harness: S.Harness
    }

    /// A conversation of 1000 messages, listed and open, answered by `script` with one tool.
    @MainActor
    static func withLongConversation(_ label: String, script: Script, _ body: @MainActor (LongConversation) async throws -> Void) async throws {
        let models = ModelManager.shared
        let model = CloudModel(
            deviceId: Storage.deviceId, model_identifier: "gpt-4.1", endpoint: KWWKParity.endpoint, token: KWWKParity.token, bodyFields: "",
            context: .huge_1m, capabilities: [.tool], response_format: .chatCompletions,
        )
        models.insertCloudModel(model)
        let originalDynamicInfo = models.includeDynamicSystemInfo
        let originalConfirmation = ModelToolAuthorization.requiresConfirmation
        models.includeDynamicSystemInfo = false
        ModelToolAuthorization.requiresConfirmation = false
        let tool = PromptCacheTools.StubTool("step") { _ in .init(text: "This step is done.") }
        ModelToolsManager.shared.toolSetProvider = { ModelToolSet(tools: [tool]) }
        defer {
            ModelToolsManager.shared.toolSetProvider = nil
            ModelToolAuthorization.requiresConfirmation = originalConfirmation
            models.includeDynamicSystemInfo = originalDynamicInfo
            models.removeCloudModel(identifier: model.id)
        }
        try await withAppArea(label) { area, scanner in
            let id = F.newId()
            let messages = (0 ..< 1000).map { number in
                (id: "m\(number)", role: number.isMultiple(of: 2) ? "user" : "assistant", text: "Message number \(number) of a long conversation.")
            }
            let package = try Conv.writeConversation(id: id, title: "Long", autoRename: false, messages: messages, creationMs: F.creationMs, root: area.conversationsURL)
            try await launch(area, scanner, listing: 1)
            let session = ConversationSessionManager.shared.session(for: id)
            await session.waitUntilOpen()
            session.models.chat = model.id
            let engine = try #require(session.engine)
            #expect(engine.openError == nil && session.messages.count >= 1000)
            engine.httpClient = script
            let conversation = try #require(ConversationManager.shared.conversation(identifier: id))
            try await quiet(id)
            try await body(.init(id: id, package: package, engine: engine, harness: .init(conversation: conversation, session: session, modelID: model.id, script: script)))
            DataAreaFiles.accessProbe = nil
            Sessions.close(id)
            try await quiet(id)
        }
    }

    /// Waits until the conversation's queue, the index and the main thread have done what was handed to them.
    @MainActor
    static func quiet(_ id: String) async throws {
        for _ in 0 ..< 4 {
            try await DataAreaQueue.conversation(id).perform {}
            await ConversationManager.shared.files.activeReconciler?.drain()
            await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
            try await Task.sleep(for: .milliseconds(300))
        }
    }

    @Test @MainActor
    func `twenty tool steps in a long conversation do not read the whole conversation again at every step`() async throws {
        let steps = 20
        let calls = (0 ..< steps).map { Script.Reply.stream(Script.calls([.init("call_\($0)", "step", "{\"query\":\"\($0)\"}")])) }
        try await Self.withLongConversation("steps", script: Script(calls + [.stream(Script.text("All done."))])) { long in
            let watcher = try #require(long.engine.watcher)
            let linesBefore = try ConvArea.contents(long.package).lines.count
            let looksBefore = watcher.looks
            let accesses = Accesses()
            accesses.watch(long.package)
            let finished = long.harness.send("Take twenty steps.", tools: true)
            try await ConvTest.waitUntil(timeout: .seconds(240)) { finished.value }
            try await Self.quiet(long.id)
            let records = try ConvArea.contents(long.package).lines.count - linesBefore
            #expect(records >= 2 * steps, "control: every step was saved, \(records) records")
            let index = accesses.index
            // Each look of the watcher reads the file whole once (`ConversationPackageWatcher.look`).
            let watched = watcher.looks - looksBefore
            let size = index.last?.bytes ?? 0
            let megabytes = Double(index.reduce(0) { $0 + $1.bytes } + watched * size) / 1_000_000
            let queues = Dictionary(grouping: accesses.all, by: \.queue).mapValues(\.count)
            let text = "\(steps) tool steps saved \(records) records; the file of \(size / 1000) KB was read whole \(index.count) times by the index and \(watched) times by the conversation's own watcher, \(String(format: "%.1f", megabytes)) MB in all"
            Self.note("\(text); accesses to the file by queue: \(queues); reloads for another device's lines: \(long.engine.foreignReloads)")
            #expect(index.count + watched <= records / 4, "\(text)")
        }
    }

    @Test @MainActor
    func `control: a long conversation that is open and left alone is not read`() async throws {
        try await Self.withLongConversation("idle", script: Script([])) { long in
            let watcher = try #require(long.engine.watcher)
            let looksBefore = watcher.looks
            let accesses = Accesses()
            accesses.watch(long.package)
            try await Task.sleep(for: .seconds(5))
            let watched = watcher.looks - looksBefore
            Self.note("control, left alone for 5 s: \(accesses.all.count) accesses to the file, \(watched) looks of the watcher")
            #expect(accesses.all.isEmpty && watched == 0, "\(accesses.all.count) accesses, \(watched) looks")
        }
    }
}
