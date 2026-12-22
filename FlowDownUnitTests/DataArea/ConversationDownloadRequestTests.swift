@preconcurrency @testable import FlowDown
import Combine
import Foundation
import os
@testable import Storage
import Testing
import UIKit

/// Asking iCloud for conversation packages that are not on this device (Ato 6193). On 砍砍's iPad (TestFlight 693) every
/// conversation stayed "Downloading from iCloud": the opened conversation's package was asked for once and never again,
/// the background asked for every package once per launch, all at once, and a failure iCloud reported was never read.
/// Now the opened conversation is asked for first (before its queue, which migration writes may hold), the background
/// asks a few at a time, every package is asked for again while it stays away, and a failure is shown and retried.
@Suite(.serialized, .globalAppState)
struct ConversationDownloadRequestTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    typealias F = DataAreaFixtures
    typealias Sessions = ConversationDataAreaSessionTests

    // MARK: Fakes

    /// iCloud as the requester sees it: what is here, what failed, and every request in order.
    final class FakeDownloads: UbiquitousDownloading, @unchecked Sendable {
        private let lock = NSLock()
        private var statuses: [String: UbiquitousDownloadStatus] = [:]
        private var requested: [String] = []
        private var requestError: Error?

        func set(_ url: URL, _ item: DataAreaItemStatus, failure: String? = nil, readError: String? = nil) {
            lock.withLock { statuses[url.lastPathComponent] = UbiquitousDownloadStatus(item: item, failure: failure, readError: readError) }
        }

        func failRequests(with error: Error?) { lock.withLock { requestError = error } }

        var requests: [String] { lock.withLock { requested } }
        func count(_ url: URL) -> Int { requests.count { $0 == url.lastPathComponent } }

        func downloadStatus(of package: URL) -> UbiquitousDownloadStatus {
            lock.withLock { statuses[package.lastPathComponent] ?? UbiquitousDownloadStatus(item: .notDownloaded) }
        }

        func startDownloading(_ package: URL) throws {
            let error = lock.withLock { () -> Error? in
                requested.append(package.lastPathComponent)
                return requestError
            }
            if let error { throw error }
        }
    }

    final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var current = Date(timeIntervalSince1970: 1_800_000_000)
        var now: Date { lock.withLock { current } }
        func advance(_ seconds: TimeInterval) { lock.withLock { current += seconds } }
    }

    static func packages(_ count: Int) -> [URL] {
        // Newest first, as the index hands them over.
        (0 ..< count).map { URL(fileURLWithPath: "/fake/Conversations/2026-12/2026-12-\(String(format: "%02d", 28 - $0))/08-00-00-pkg\($0).fdconv", isDirectory: true) }
    }

    static func requester(
        _ downloads: FakeDownloads, _ clock: Clock, maxBackground: Int = 3,
    ) -> ConversationDownloadRequester {
        var configuration = ConversationDownloadRequester.Configuration()
        configuration.maxBackground = maxBackground
        configuration.maxBackgroundWhileOpening = 1
        configuration.rerequestInterval = 30
        configuration.failureRetryInterval = 10
        configuration.rotateAfter = 120
        return ConversationDownloadRequester(downloads: downloads, configuration: configuration, now: { clock.now }, autoTick: false, label: "test.downloads.\(UUID().uuidString)")
    }

    // MARK: The Requester

    /// The background asks for a few packages at a time, newest first; one that arrives frees its place for the next.
    @Test
    func `background requests are limited and newest first`() {
        let downloads = FakeDownloads()
        let clock = Clock()
        let requester = Self.requester(downloads, clock, maxBackground: 3)
        let packages = Self.packages(10)

        requester.enqueueBackground(packages)
        requester.waitUntilIdle()
        #expect(downloads.requests == packages.prefix(3).map(\.lastPathComponent), "three at a time, newest first")
        #expect(requester.backgroundInFlight.count == 3 && requester.backgroundPending.count == 7)

        // Handing the same packages over again (the next pass of the index) changes nothing.
        requester.enqueueBackground(packages)
        requester.waitUntilIdle()
        #expect(downloads.requests.count == 3)

        downloads.set(packages[0], .downloaded)
        downloads.set(packages[1], .downloaded)
        requester.tick()
        #expect(downloads.requests == packages.prefix(5).map(\.lastPathComponent), "two arrived: the next two are asked for")
        #expect(requester.backgroundInFlight.count == 3)

        // Packages already here when their turn comes are skipped, never asked for.
        downloads.set(packages[5], .downloaded)
        downloads.set(packages[2], .downloaded)
        requester.tick()
        #expect(!downloads.requests.contains(packages[5].lastPathComponent))
        #expect(downloads.requests.last == packages[6].lastPathComponent)
        #expect(requester.backgroundInFlight.count <= 3)
    }

    /// A package still away is asked for again every 30 s; one away for long goes to the end of the line so the others
    /// are asked for; and one evicted again after it arrived is asked for again on the next pass (it used to be asked
    /// for once per launch).
    @Test
    func `packages still away are asked for again, and evicted ones on the next pass`() {
        let downloads = FakeDownloads()
        let clock = Clock()
        let requester = Self.requester(downloads, clock, maxBackground: 1)
        let packages = Self.packages(3)

        requester.enqueueBackground(packages)
        requester.waitUntilIdle()
        #expect(downloads.requests == [packages[0].lastPathComponent])

        clock.advance(10)
        requester.tick()
        #expect(downloads.count(packages[0]) == 1, "not again within 30 s")
        clock.advance(21)
        requester.tick()
        #expect(downloads.count(packages[0]) == 2, "again after 30 s")

        clock.advance(90)
        requester.tick()
        #expect(downloads.requests.last == packages[1].lastPathComponent, "away for 2 minutes: the next one gets its turn")
        #expect(requester.backgroundPending.map(\.lastPathComponent).last == packages[0].lastPathComponent, "and it waits at the end of the line")

        // packages[1] arrives, then iCloud evicts it; the next pass of the index hands it over again.
        downloads.set(packages[1], .downloaded)
        requester.tick()
        downloads.set(packages[1], .notDownloaded)
        let before = downloads.count(packages[1])
        requester.enqueueBackground([packages[1]])
        requester.waitUntilIdle()
        for _ in 0 ..< 5 {
            clock.advance(125)
            requester.tick()
        }
        #expect(downloads.count(packages[1]) > before, "an evicted package is asked for again")
    }

    /// The opened conversation is asked for at once, ahead of the line, and holds the background to one at a time while
    /// it is waited for; again every 30 s while it stays away; and once here the background goes on as before.
    @Test
    func `the opened conversation is asked for first and again while it is waited for`() {
        let downloads = FakeDownloads()
        let clock = Clock()
        let requester = Self.requester(downloads, clock, maxBackground: 3)
        let packages = Self.packages(8)
        let opened = URL(fileURLWithPath: "/fake/Conversations/2025-01/2025-01-02/09-00-00-opened.fdconv", isDirectory: true)

        requester.enqueueBackground(packages)
        requester.waitUntilIdle()
        #expect(downloads.requests.count == 3)

        let status = requester.requestOpened(opened, conversationId: "opened")
        #expect(status.item == .notDownloaded && status.failure == nil)
        #expect(downloads.requests.last == opened.lastPathComponent, "asked for at once, before the packages waiting in line")

        // While it is waited for, background packages that arrive are not replaced beyond one at a time.
        downloads.set(packages[0], .downloaded)
        downloads.set(packages[1], .downloaded)
        downloads.set(packages[2], .downloaded)
        requester.tick()
        #expect(requester.backgroundInFlight.count == 1, "one background package at a time while the opened one is away")

        // The session looks every few seconds: asked again only every 30 s.
        clock.advance(5)
        requester.requestOpened(opened, conversationId: "opened")
        #expect(downloads.count(opened) == 1)
        clock.advance(26)
        requester.requestOpened(opened, conversationId: "opened")
        #expect(downloads.count(opened) == 2, "asked for again after 30 s")
        clock.advance(31)
        requester.tick()
        #expect(downloads.count(opened) == 3, "the requester asks again by itself too, while the session's queue is busy")

        // Here: the background goes back to three at a time.
        downloads.set(opened, .downloaded)
        #expect(requester.requestOpened(opened).item == .downloaded)
        requester.tick()
        #expect(requester.backgroundInFlight.count == 3)
    }

    /// iCloud's failure is surfaced and the package is asked for again soon; a request that throws is a failure too;
    /// the failure clears once a request goes through.
    @Test
    func `a download failure is surfaced and retried`() {
        let downloads = FakeDownloads()
        let clock = Clock()
        let requester = Self.requester(downloads, clock)
        let opened = URL(fileURLWithPath: "/fake/Conversations/2025-01/2025-01-02/09-00-00-failing.fdconv", isDirectory: true)

        downloads.set(opened, .notDownloaded, failure: "The iCloud server is not reachable.")
        let first = requester.requestOpened(opened, conversationId: "failing")
        #expect(first.failure == "The iCloud server is not reachable.")
        #expect(requester.lastFailure(for: opened) == "The iCloud server is not reachable.")
        #expect(downloads.count(opened) == 1)

        clock.advance(11)
        #expect(requester.requestOpened(opened).failure != nil)
        #expect(downloads.count(opened) == 2, "retried after 10 s, not 30 s")

        // The request itself throws.
        downloads.set(opened, .notDownloaded)
        downloads.failRequests(with: NSError(domain: NSCocoaErrorDomain, code: NSUbiquitousFileUnavailableError, userInfo: [NSLocalizedDescriptionKey: "Not enough iCloud storage."]))
        clock.advance(11)
        let thrown = requester.requestOpened(opened)
        #expect(thrown.failure == "Not enough iCloud storage.")
        clock.advance(1)
        #expect(requester.requestOpened(opened).failure == "Not enough iCloud storage.", "the failure stands until the next request")

        downloads.failRequests(with: nil)
        clock.advance(11)
        #expect(requester.requestOpened(opened).failure == nil, "a request that goes through clears it")
        #expect(requester.lastFailure(for: opened) == nil)
    }

    /// The index hands its not-downloaded packages to the requester on every pass (bounded), not once per launch.
    @Test
    func `the index asks for not-downloaded packages through the requester on every pass`() throws {
        try DataAreaSandbox.with("index-downloads") { sandbox in
            let area = try ConvArea.iCloudArea(sandbox, downloads: DataAreaNotes<String>())
            let index = try ConversationIndex(fileURL: sandbox.folder.appendingPathComponent("index.sqlite"), rootIdentity: area.identity)
            let downloads = FakeDownloads()
            let clock = Clock()
            let requester = Self.requester(downloads, clock, maxBackground: 2)
            let reconciler = ConversationIndexReconciler(area: area, index: index, downloadRequester: requester)
            defer { reconciler.stopAndWait() }
            let snapshots = Self.packages(4).map {
                DataAreaPackageSnapshot(relativePath: $0.pathComponents.suffix(3).joined(separator: "/"), packageURL: $0, isDownloaded: false, jsonlSize: -1, jsonlMtimeMs: -1)
            }

            reconciler.requestDownloadsNewestFirst(from: snapshots)
            requester.waitUntilIdle()
            #expect(downloads.requests == snapshots.prefix(2).map(\.packageURL.lastPathComponent))

            // The first arrives and is evicted again; the next pass asks for it again.
            downloads.set(snapshots[0].packageURL, .downloaded)
            requester.tick()
            downloads.set(snapshots[0].packageURL, .notDownloaded)
            reconciler.requestDownloadsNewestFirst(from: snapshots)
            requester.waitUntilIdle()
            downloads.set(snapshots[1].packageURL, .downloaded)
            downloads.set(snapshots[2].packageURL, .downloaded)
            requester.tick()
            #expect(downloads.count(snapshots[0].packageURL) == 2, "asked for again on a later pass")
        }
    }

    // MARK: Stalled Downloads

    /// While an opened conversation is waited for, the background still asks for three packages at a time, and one that
    /// stays away gives its place to the next after 45 s instead of 120 s.
    @Test
    func `three background requests run beside the opened conversation and rotate after 45 s`() {
        let downloads = FakeDownloads()
        let clock = Clock()
        let requester = ConversationDownloadRequester(downloads: downloads, now: { clock.now }, autoTick: false, label: "test.downloads.\(UUID().uuidString)")
        let packages = Self.packages(8)
        let opened = URL(fileURLWithPath: "/fake/Conversations/2025-01/2025-01-02/09-00-00-opened.fdconv", isDirectory: true)

        requester.requestOpened(opened, conversationId: "opened")
        requester.enqueueBackground(packages)
        requester.waitUntilIdle()
        #expect(downloads.requests == [opened.lastPathComponent] + packages.prefix(3).map(\.lastPathComponent))

        clock.advance(44)
        requester.requestOpened(opened)
        requester.tick()
        #expect(downloads.count(packages[3]) == 0, "not yet")
        clock.advance(2)
        requester.requestOpened(opened)
        requester.tick()
        #expect(packages[3 ..< 6].allSatisfy { downloads.count($0) == 1 }, "the next three after 45 s")
        #expect(requester.backgroundInFlight.count == 3)
        #expect(requester.backgroundPending == Array(packages[6...]) + requester.backgroundPending.suffix(3), "those still away wait behind the others")
        #expect(Set(requester.backgroundPending.suffix(3)) == Set(packages.prefix(3)))
    }

    /// A newer package found later goes before the older ones still in line.
    @Test
    func `a newer package goes ahead of older ones in line`() {
        let downloads = FakeDownloads()
        let requester = Self.requester(downloads, Clock(), maxBackground: 1)
        let packages = Self.packages(5)
        requester.enqueueBackground(Array(packages[2...]))
        requester.waitUntilIdle()
        requester.enqueueBackground(packages)
        requester.waitUntilIdle()
        #expect(requester.backgroundInFlight == [packages[2]])
        #expect(requester.backgroundPending == [packages[0], packages[1], packages[3], packages[4]])
    }

    /// A package whose state cannot be read three times in a row has failed, with the reason; one good read clears it.
    @Test
    func `unreadable download state counts as a failure after three looks`() {
        let downloads = FakeDownloads()
        let clock = Clock()
        let requester = Self.requester(downloads, clock)
        let opened = Self.packages(1)[0]
        downloads.set(opened, .notDownloaded, readError: "Permission denied.")
        #expect(requester.requestOpened(opened).failure == nil)
        #expect(requester.requestOpened(opened).failure == nil)
        #expect(requester.requestOpened(opened).failure == "Permission denied.")
        #expect(requester.lastFailure(for: opened) == "Permission denied.")
        downloads.set(opened, .notDownloaded)
        clock.advance(11)
        #expect(requester.requestOpened(opened).failure == nil)
        #expect(requester.lastFailure(for: opened) == nil)
    }

    /// The folder of a package can be here without its files: each file that is not here is asked for by its real name,
    /// beside the package. One with no folder yet is asked for alone.
    @Test
    func `a request asks for the package and each file in it that is not here`() throws {
        try DataAreaSandbox.with("download-children") { sandbox in
            let notes = DataAreaNotes<String>()
            let area = try ConvArea.iCloudArea(sandbox, downloads: notes)
            let downloads = DataAreaPackageDownloads(area: area)
            let package = try F.package(id: F.newId(), entries: ["m1"], attachments: ["here.png": Data([1])], root: area.conversationsURL)
            let jsonl = ConversationPackage.jsonlURL(package: package)
            let attachments = package.appendingPathComponent(ConversationFileFormat.attachmentsDirectoryName, isDirectory: true)
            try FileManager.default.removeItem(at: jsonl)
            try F.placeholder(for: jsonl)
            try F.placeholder(for: attachments.appendingPathComponent("away.png"))

            #expect(downloads.downloadStatus(of: package).item == .notDownloaded)
            try downloads.startDownloading(package)
            #expect(notes.all == [package.lastPathComponent, jsonl.lastPathComponent, "away.png"])
            #expect(downloads.downloadDetails(of: package).contains("conversation.jsonl [placeholder]"))

            let away = ConversationPackage.packageURL(root: area.conversationsURL, conversationId: F.newId(), creationMilliseconds: F.creationMs + 5000)
            try F.placeholder(for: away)
            try downloads.startDownloading(away)
            #expect(notes.all.count == 4 && notes.all.last == away.lastPathComponent)
        }
    }

    /// The folder is here and asking for it goes through, but its jsonl is refused: that is a failure, not "downloading".
    @Test
    func `a refused jsonl request is a failure`() throws {
        try DataAreaSandbox.with("download-jsonl-refused") { sandbox in
            let area = ICloudDataArea(
                rootURL: sandbox.container.appendingPathComponent("FlowDown", isDirectory: true), identity: "icloud-refused", versions: FakeVersionProvider(),
                download: { url in
                    guard url.lastPathComponent == ConversationFileFormat.jsonlFileName else { return }
                    throw NSError(domain: NSCocoaErrorDomain, code: NSUbiquitousFileUnavailableError, userInfo: [NSLocalizedDescriptionKey: "Refused."])
                },
            )
            let package = try F.package(id: F.newId(), entries: ["m1"], root: area.conversationsURL)
            let jsonl = ConversationPackage.jsonlURL(package: package)
            try FileManager.default.removeItem(at: jsonl)
            try F.placeholder(for: jsonl)
            let requester = ConversationDownloadRequester(downloads: DataAreaPackageDownloads(area: area), autoTick: false, label: "test.downloads.\(UUID().uuidString)")
            #expect(requester.requestOpened(package).failure == "Refused.")
        }
    }

    /// The error the metadata query reports for a package or its jsonl reaches the requester as its failure, and clears
    /// once the query no longer reports it. A directory scan, which does not look, changes nothing.
    @Test
    func `metadata download errors are failures until they are no longer reported`() throws {
        try DataAreaSandbox.with("download-metadata-error") { sandbox in
            let area = try ConvArea.iCloudArea(sandbox, downloads: DataAreaNotes<String>())
            let index = try ConversationIndex(fileURL: sandbox.folder.appendingPathComponent("index.sqlite"), rootIdentity: area.identity)
            let requester = Self.requester(FakeDownloads(), Clock())
            let reconciler = ConversationIndexReconciler(area: area, index: index, scanner: ConversationIndexTests.FakeScanner(), downloadRequester: requester)
            defer { reconciler.stopAndWait() }
            let failing = ConversationPackage.packageURL(root: area.conversationsURL, conversationId: F.newId(), creationMilliseconds: F.creationMs)
            let here = try F.package(id: F.newId(), entries: ["m1"], root: area.conversationsURL, creationMs: F.creationMs + 5000)
            let error = NSError(domain: NSCocoaErrorDomain, code: NSUbiquitousFileUnavailableError, userInfo: [NSLocalizedDescriptionKey: "The server is busy."])
            func discovery(_ error: Error?) -> DataAreaDiscovery {
                UbiquitousMetadataPackageScanner.discovery(
                    from: [
                        .init(url: failing, downloadingStatus: NSMetadataUbiquitousItemDownloadingStatusNotDownloaded, downloadingError: error),
                        .init(url: here, downloadingStatus: NSMetadataUbiquitousItemDownloadingStatusCurrent, downloadingError: error),
                    ],
                    conversationsURL: area.conversationsURL, deletedURL: area.deletedURL,
                )
            }

            #expect(discovery(error).downloadFailures?.count == 1, "only the package that is not here")
            reconciler.reconcile(discovery: discovery(error))
            requester.waitUntilIdle()
            #expect(requester.lastFailure(for: failing) == "The server is busy.")
            #expect(requester.lastFailure(for: here) == nil)

            var scan = discovery(nil)
            scan.downloadFailures = nil
            reconciler.reconcile(discovery: scan)
            #expect(requester.lastFailure(for: failing) == "The server is busy.")

            reconciler.reconcile(discovery: discovery(nil))
            #expect(requester.lastFailure(for: failing) == nil)
        }
    }

    /// On a warm launch the packages the cached index lists as not here are asked for before the clean-up and the first
    /// listing, newest first and a few at a time.
    @Test
    func `a warm launch asks for the packages of the cached index before any scan`() throws {
        try DataAreaSandbox.with("download-warm") { sandbox in
            let area = try ConvArea.iCloudArea(sandbox, downloads: DataAreaNotes<String>())
            let index = try ConversationIndex(fileURL: sandbox.folder.appendingPathComponent("index.sqlite"), rootIdentity: area.identity)
            for (number, isHere) in [false, true, false, false].enumerated() {
                let path = "2026-12/2026-12-0\(number + 1)/08-00-00-pkg\(number).fdconv"
                try index.upsert(
                    ConversationIndexEntry(id: ConversationIndex.placeholderId(forPackagePath: path), packagePath: path, createdMs: F.creationMs + Int64(number), isDownloaded: isHere),
                    messages: nil, replaceFTS: false,
                )
            }
            let downloads = FakeDownloads()
            let requester = Self.requester(downloads, Clock(), maxBackground: 2)
            let reconciler = ConversationIndexReconciler(area: area, index: index, scanner: ConversationIndexTests.FakeScanner(), downloadRequester: requester)
            let beforeScan = DataAreaNotes<[String]>()
            reconciler.start(initialFullBuild: false, beforeFirstScan: {
                requester.waitUntilIdle()
                beforeScan.add(downloads.requests)
            })
            reconciler.reconcile(discovery: DataAreaDiscovery())
            reconciler.stopAndWait()
            #expect(beforeScan.all == [["08-00-00-pkg3.fdconv", "08-00-00-pkg2.fdconv"]])
        }
    }

    // MARK: The Session

    /// Opening a conversation whose package is not downloaded asks iCloud for it at once, even while its conversation's
    /// queue is held (as migration writes hold it); the list then says it is downloading, never "Thinking…".
    @Test @MainActor
    func `opening a not-downloaded conversation asks for it first, even while its queue is busy`() async throws {
        try await Sessions.withArea("download-opened-first", iCloud: true) { area in
            let id = F.newId()
            ConversationManager.shared.files.made(Conversation.inMemory(id: id, creation: ConvArea.creation()), info: ConversationInfo(title: "In iCloud"))
            ConversationManager.shared.scanAll()
            let package = ConversationPackage.packageURL(root: area.root, conversationId: id, creationMilliseconds: F.creationMs)
            let placeholder = try F.placeholder(for: package)

            // Migration holds the conversation's queue.
            let gate = DispatchSemaphore(value: 0)
            DataAreaQueue.conversation(id).enqueue { gate.wait() }
            defer { gate.signal() }

            let session = ConversationSessionManager.shared.session(for: id)
            let listView = ConversationLaunchLoadTests.listView(for: session)
            try await ConvTest.waitUntil(timeout: .seconds(3)) { area.downloads.all.contains(package.lastPathComponent) }
            #expect(session.engine?.isOpening == true, "asked for before the open got its queue")

            gate.signal()
            await session.waitUntilOpen()
            #expect(session.engine?.isWaitingForDownload == true)
            #expect(session.loadState.value == .downloading)
            try await Task.sleep(for: .milliseconds(1300))
            #expect(session.activityText.value == nil && !ConversationLaunchLoadTests.showsThinking(listView), "no Thinking row")
            try await ConvTest.waitUntil(timeout: .seconds(2)) { ConversationLaunchLoadTests.showsNotice(listView, "Load.downloading") }

            // It arrives: opened.
            try FileManager.default.removeItem(at: placeholder)
            try F.package(id: id, entries: ["m1"], root: area.root)
            try await ConvTest.waitUntil(timeout: .seconds(20)) { session.loadState.value == .loaded }
            Sessions.close(id)
            ConversationManager.shared.deleteConversation(identifier: id)
        }
    }

    /// A download iCloud refuses shows its reason in the list (not "Thinking…", not a bare "downloading"), is asked for
    /// again, and the conversation opens once it arrives.
    @Test @MainActor
    func `a failed download shows its reason, is retried, and opens once it arrives`() async throws {
        let originalConfiguration = ConversationDownloadRequester.defaultConfiguration
        var configuration = originalConfiguration
        configuration.failureRetryInterval = 0.5
        configuration.rerequestInterval = 1
        ConversationDownloadRequester.defaultConfiguration = configuration
        defer { ConversationDownloadRequester.defaultConfiguration = originalConfiguration }

        let sandbox = try DataAreaSandbox("download-failure")
        defer { sandbox.finish() }
        let failing = OSAllocatedUnfairLock(initialState: true)
        let requests = DataAreaNotes<String>()
        let area = ICloudDataArea(
            rootURL: sandbox.container.appendingPathComponent("FlowDown", isDirectory: true), identity: DataAreaChooser.identity(token: DataAreaSandbox.tokenA),
            versions: FakeVersionProvider(), download: { url in
                requests.add(url.lastPathComponent)
                if failing.withLock({ $0 }) {
                    throw NSError(domain: NSCocoaErrorDomain, code: NSUbiquitousFileUnavailableError, userInfo: [NSLocalizedDescriptionKey: "The iCloud server is not reachable."])
                }
            },
        )
        try FileManager.default.createDirectory(at: area.conversationsURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: area.deletedURL, withIntermediateDirectories: true)
        sandbox.register(area)
        DataAreaRegistry.registerLocalState(sandbox.directories.local, forConversationsRoot: area.conversationsURL)
        let root = area.conversationsURL
        let originalRoot = FDConvSession.packageRoot
        FDConvSession.packageRoot = { root }
        defer {
            FDConvSession.packageRoot = originalRoot
            ConversationManager.shared.files.reset()
            ConversationManager.shared.scanAll()
        }

        let id = F.newId()
        ConversationManager.shared.files.made(Conversation.inMemory(id: id, creation: ConvArea.creation()), info: ConversationInfo(title: "Failing"))
        ConversationManager.shared.scanAll()
        let package = ConversationPackage.packageURL(root: root, conversationId: id, creationMilliseconds: F.creationMs)
        let placeholder = try F.placeholder(for: package)

        let session = ConversationSessionManager.shared.session(for: id)
        let listView = ConversationLaunchLoadTests.listView(for: session)
        await session.waitUntilOpen()
        try await ConvTest.waitUntil(timeout: .seconds(5)) {
            if case .downloadFailed = session.loadState.value { true } else { false }
        }
        guard case let .downloadFailed(reason) = session.loadState.value else { return }
        #expect(reason.contains("not reachable"))
        try await ConvTest.waitUntil(timeout: .seconds(2)) { ConversationLaunchLoadTests.showsNotice(listView, "Load.downloadFailed") }
        #expect(!ConversationLaunchLoadTests.showsThinking(listView), "no Thinking row")
        let notice = listView.entries.compactMap { if case let .hint(hintID, text) = $0, hintID == "Load.downloadFailed" { text } else { nil } }.first
        #expect(notice?.contains("not reachable") == true, "the reason is shown")
        try await ConvTest.waitUntil(timeout: .seconds(10)) { requests.all.count { $0 == package.lastPathComponent } >= 2 }

        // iCloud recovers: the next request goes through, and the list says it is downloading again.
        failing.withLock { $0 = false }
        try await ConvTest.waitUntil(timeout: .seconds(15)) { session.loadState.value == .downloading }

        try FileManager.default.removeItem(at: placeholder)
        try F.package(id: id, entries: ["m1"], root: root)
        try await ConvTest.waitUntil(timeout: .seconds(20)) { session.loadState.value == .loaded }
        Sessions.close(id)
        ConversationManager.shared.deleteConversation(identifier: id)
    }

    // MARK: The Sidebar Dot

    /// A failed download turns the row's dot red with iCloud's reason (tool tip, long-press header, accessibility value);
    /// it wins over the gray "downloading" dot but not over an unreadable package; once a request goes through the red
    /// dot goes away again.
    @Test @MainActor
    func `a failed download shows the red sidebar dot with its reason, and clears when a request goes through`() async throws {
        #expect(SidebarConversationRowStatus.resolve(isUnavailable: false, isDownloading: true, downloadFailure: "Offline.") == .downloadFailed("Offline."))
        #expect(SidebarConversationRowStatus.resolve(isUnavailable: true, isDownloading: true, downloadFailure: "Offline.") == .unavailable)
        #expect(SidebarConversationRowStatus.resolve(isUnavailable: false, isDownloading: true, downloadFailure: nil) == .downloading)
        let failed = SidebarConversationRowStatus.downloadFailed("The iCloud server is not reachable.")
        #expect(failed.reason.contains("The iCloud server is not reachable") && !failed.reason.contains("reachable.."))

        try await Sessions.withArea("download-dot", iCloud: true) { area in
            ConversationDownloadFailures.shared.install()
            ConversationDownloadFailures.shared.reset()
            defer { ConversationDownloadFailures.shared.reset() }
            let id = F.newId()
            let conv = Conversation.inMemory(id: id, creation: ConvArea.creation())
            conv.update(\.title, to: "Refused by iCloud")
            ConversationManager.shared.files.made(conv, info: ConversationInfo(title: "Refused by iCloud"))
            ConversationManager.shared.scanAll()
            let path = try #require(ConversationManager.shared.packageRelativePath(for: id))
            let package = area.root.appendingPathComponent(path, isDirectory: true)
            #expect(SidebarConversationRowStatus.current(for: id) == nil)

            let changeNotes = DataAreaNotes<Int>()
            let observer = ConversationDownloadFailures.shared.changed.sink { changeNotes.add(1) }
            defer { observer.cancel() }

            let downloads = FakeDownloads()
            let clock = Clock()
            let requester = Self.requester(downloads, clock)
            downloads.set(package, .notDownloaded, failure: "The iCloud server is not reachable.")
            requester.requestOpened(package, conversationId: id)
            try await ConvTest.waitUntil(timeout: .seconds(2)) { changeNotes.all.count >= 1 }
            #expect(SidebarConversationRowStatus.current(for: id) == .downloadFailed("The iCloud server is not reachable."))

            let cell = ConversationSelectionView.Cell(style: .default, reuseIdentifier: "Cell")
            cell.use(ConversationManager.shared.conversation(identifier: id))
            #expect(cell.rowStatus == .downloadFailed("The iCloud server is not reachable."))
            #expect(cell.rowStatus?.dotColor == .systemRed)
            #expect(cell.accessibilityValue?.contains("The iCloud server is not reachable") == true, "the reason is the accessibility value")

            // iCloud recovers: the next request goes through and the red dot goes.
            downloads.set(package, .notDownloaded)
            clock.advance(11)
            #expect(requester.requestOpened(package).failure == nil)
            try await ConvTest.waitUntil(timeout: .seconds(2)) { changeNotes.all.count >= 2 }
            #expect(SidebarConversationRowStatus.current(for: id) == nil)
            ConversationManager.shared.deleteConversation(identifier: id)
        }
    }

    /// The notice for a failed download reads as one sentence whatever iCloud's reason ends with.
    @Test
    func `the failed download notice names the reason`() {
        guard case let .hint(id, text)? = MessageListView.loadNotice(for: .downloadFailed("The network connection was lost.")) else {
            Issue.record("no notice")
            return
        }
        #expect(id == "Load.downloadFailed")
        #expect(text.contains("The network connection was lost") && !text.contains("lost.."))
        #expect(MessageListView.downloadFailureReason("网络连接已中断。") == "网络连接已中断")
    }
}
