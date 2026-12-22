import Combine
import Darwin
@preconcurrency @testable import FlowDown
import Foundation
import os
@testable import Storage
import Testing

/// Deterministic BEFORE/AFTER benchmark for P0 launch/idle overheating ("打开浮望会发烫") and iCloud
/// "你的设备未能连接服务器" retry storms across 2,500 conversations and 10-minute simulated windows.
@Suite(.serialized, .globalAppState)
struct LaunchHeatBenchmarkTests {
    private static func processCPUTimeSeconds() -> Double {
        var ts = timespec()
        guard clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &ts) == 0 else { return 0 }
        return Double(ts.tv_sec) + Double(ts.tv_nsec) / 1_000_000_000.0
    }

    private final class CountingDownloads: UbiquitousDownloading, @unchecked Sendable {
        private let lock = NSLock()
        private var statuses: [String: UbiquitousDownloadStatus] = [:]
        private var requestError: Error?
        private var _statusCalls = 0
        private var _startCalls = 0
        private var _detailCalls = 0

        var statusCalls: Int { lock.withLock { _statusCalls } }
        var startCalls: Int { lock.withLock { _startCalls } }
        var detailCalls: Int { lock.withLock { _detailCalls } }

        func setAll(_ urls: [URL], status: UbiquitousDownloadStatus) {
            lock.withLock {
                for url in urls { statuses[url.lastPathComponent] = status }
            }
        }

        func failRequests(with error: Error?) {
            lock.withLock { requestError = error }
        }

        func downloadStatus(of package: URL) -> UbiquitousDownloadStatus {
            lock.withLock {
                _statusCalls += 1
                return statuses[package.lastPathComponent] ?? UbiquitousDownloadStatus(item: .notDownloaded)
            }
        }

        func startDownloading(_ package: URL) throws {
            let error = lock.withLock { () -> Error? in
                _startCalls += 1
                return requestError
            }
            if let error { throw error }
        }

        func downloadDetails(of _: URL) -> String {
            lock.withLock { _detailCalls += 1 }
            return "[status NotDownloaded, downloading no, error server unavailable]"
        }
    }

    private final class VirtualClock: @unchecked Sendable {
        private let lock = NSLock()
        private var current = Date(timeIntervalSince1970: 1_800_000_000)
        var now: Date { lock.withLock { current } }
        func advance(to target: Date) { lock.withLock { current = max(current, target) } }
        func advance(_ seconds: TimeInterval) { lock.withLock { current += seconds } }
    }

    private static func makePackageURLs(count: Int, root: URL) -> [URL] {
        // Newest first, spread across realistic yyyy-MM/yyyy-MM-dd hierarchy.
        var urls: [URL] = []
        urls.reserveCapacity(count)
        for i in 0 ..< count {
            let dayOffset = i / 20
            let month = 12 - (dayOffset / 28) % 12
            let year = 2026 - (dayOffset / 336)
            let day = 28 - (dayOffset % 28)
            let sec = i % 60
            let min = (i / 60) % 60
            let rel = String(
                format: "%04d-%02d/%04d-%02d-%02d/08-%02d-%02d-pkg%04d.fdconv",
                year, month, year, month, day, min, sec, i,
            )
            urls.append(root.appendingPathComponent(rel, isDirectory: true))
        }
        return urls
    }

    @Test
    func `benchmark AFTER fix across 2500 conversations and 10 minute idle window`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()

        let root = URL(fileURLWithPath: "/fake/Conversations", isDirectory: true)
        let allPackages = Self.makePackageURLs(count: 2500, root: root)
        let undownloaded = Array(allPackages.prefix(1000))
        let serverError = NSError(
            domain: NSCocoaErrorDomain,
            code: NSUbiquitousFileUbiquityServerNotAvailable,
            userInfo: [NSLocalizedDescriptionKey: "你的设备未能连接服务器。"],
        )

        // --- Benchmark A: 1,000 failing undownloaded packages over 10-minute (600s) window ---
        do {
            let downloads = CountingDownloads()
            downloads.setAll(undownloaded, status: UbiquitousDownloadStatus(item: .notDownloaded, failure: serverError.localizedDescription))
            downloads.failRequests(with: serverError)
            let clock = VirtualClock()
            let config = ConversationDownloadRequester.Configuration()
            let requester = ConversationDownloadRequester(
                downloads: downloads,
                configuration: config,
                now: { clock.now },
                autoTick: false,
                label: "bench.heat.failing.\(UUID().uuidString)",
            )
            let failureEvents = OSAllocatedUnfairLock(initialState: 0)
            let prevObserver = ConversationDownloadRequester.failureObserver
            ConversationDownloadRequester.failureObserver = { _, _ in
                failureEvents.withLock { $0 += 1 }
            }
            defer { ConversationDownloadRequester.failureObserver = prevObserver }

            let cpuStart = Self.processCPUTimeSeconds()
            let wallStart = CFAbsoluteTimeGetCurrent()
            let endTime = clock.now.addingTimeInterval(600)

            requester.enqueueBackground(undownloaded)
            requester.waitUntilIdle()

            // AFTER uses deadline-driven scheduling (`nextWakeupDate`), waking ONLY when a retry/probe is actually due.
            var wakeups = 0
            while let nextWake = requester.nextWakeupDate(at: clock.now), nextWake <= endTime {
                let target = max(nextWake, clock.now.addingTimeInterval(0.05))
                guard target <= endTime else { break }
                clock.advance(to: target)
                requester.tick()
                wakeups += 1
            }

            let wallMs = (CFAbsoluteTimeGetCurrent() - wallStart) * 1000
            let cpuMs = (Self.processCPUTimeSeconds() - cpuStart) * 1000
            let failures = failureEvents.withLock { $0 }
            print(
                "[HEAT-BENCH-A] failing_1000_600s "
                    + "wakeups=\(wakeups) "
                    + "startDownloading=\(downloads.startCalls) "
                    + "downloadStatus=\(downloads.statusCalls) "
                    + "downloadDetails=\(downloads.detailCalls) "
                    + "failureEvents=\(failures) "
                    + String(format: "cpuMs=%.2f wallMs=%.2f", cpuMs, wallMs),
            )
            #expect(wakeups <= 10, "deadline-driven circuit breaker must cut 300 wakeups to <= 10")
            #expect(downloads.startCalls <= 12, "global backoff must cut 366 startDownloading calls to <= 12")
            #expect(downloads.statusCalls <= 20, "must cut 1,836 status probes to <= 20")
        }

        // --- Benchmark B: 1,000 silently stalled undownloaded packages over 10-minute (600s) window ---
        do {
            let downloads = CountingDownloads()
            downloads.setAll(undownloaded, status: UbiquitousDownloadStatus(item: .notDownloaded))
            let clock = VirtualClock()
            let config = ConversationDownloadRequester.Configuration()
            let requester = ConversationDownloadRequester(
                downloads: downloads,
                configuration: config,
                now: { clock.now },
                autoTick: false,
                label: "bench.heat.stalled.\(UUID().uuidString)",
            )

            let cpuStart = Self.processCPUTimeSeconds()
            let wallStart = CFAbsoluteTimeGetCurrent()
            let endTime = clock.now.addingTimeInterval(600)

            requester.enqueueBackground(undownloaded)
            requester.waitUntilIdle()

            var wakeups = 0
            while let nextWake = requester.nextWakeupDate(at: clock.now), nextWake <= endTime {
                let target = max(nextWake, clock.now.addingTimeInterval(0.05))
                guard target <= endTime else { break }
                clock.advance(to: target)
                requester.tick()
                wakeups += 1
            }

            let wallMs = (CFAbsoluteTimeGetCurrent() - wallStart) * 1000
            let cpuMs = (Self.processCPUTimeSeconds() - cpuStart) * 1000
            print(
                "[HEAT-BENCH-B] stalled_1000_600s "
                    + "wakeups=\(wakeups) "
                    + "startDownloading=\(downloads.startCalls) "
                    + "downloadStatus=\(downloads.statusCalls) "
                    + "downloadDetails=\(downloads.detailCalls) "
                    + String(format: "cpuMs=%.2f wallMs=%.2f", cpuMs, wallMs),
            )
            #expect(wakeups <= 60, "stalled wakeup count should drop dramatically vs 300")
            #expect(downloads.startCalls <= 80, "stalled startDownloading calls should drop vs 126")
            #expect(downloads.statusCalls <= 250, "stalled status probes should drop dramatically vs 1,836")
        }

        // --- Benchmark C: UbiquitousSmallFileScanner under 200 conversation metadata update bursts (2,500 conv + 20 small files) ---
        try DataAreaSandbox.with("bench-small-file-burst") { sandbox in
            let downloadCalls = OSAllocatedUnfairLock(initialState: 0)
            let area = ICloudDataArea(
                rootURL: sandbox.container.appendingPathComponent("FlowDown", isDirectory: true),
                identity: DataAreaChooser.identity(token: DataAreaSandbox.tokenA),
                versions: FakeVersionProvider(),
                download: { _ in downloadCalls.withLock { $0 += 1 } },
            )
            try sandbox.directories.prepare()
            for folder in [area.conversationsURL, area.deletedURL, area.modelsURL, area.mcpURL, area.templatesURL] {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            }
            let scanner = UbiquitousSmallFileScanner(area: area)
            let query = scanner.makeMetadataQuery()
            let predicate = query.predicate

            var allItems: [UbiquitousMetadataPackageScanner.MetadataItemSnapshot] = []
            allItems.reserveCapacity(2520)
            for url in Self.makePackageURLs(count: 2500, root: area.conversationsURL) {
                allItems.append(.init(url: url, downloadingStatus: NSMetadataUbiquitousItemDownloadingStatusNotDownloaded))
            }
            for i in 0 ..< 10 {
                let name = i < 2 ? ".m\(i).fdmodel.icloud" : "m\(i).fdmodel"
                let status = i < 2 ? NSMetadataUbiquitousItemDownloadingStatusNotDownloaded : NSMetadataUbiquitousItemDownloadingStatusCurrent
                allItems.append(.init(url: area.modelsURL.appendingPathComponent(name), downloadingStatus: status))
            }
            for i in 0 ..< 5 {
                allItems.append(.init(url: area.mcpURL.appendingPathComponent("s\(i).fdmcp"), downloadingStatus: NSMetadataUbiquitousItemDownloadingStatusCurrent))
            }
            for i in 0 ..< 5 {
                allItems.append(.init(url: area.templatesURL.appendingPathComponent("t\(i).fdtemplate"), downloadingStatus: NSMetadataUbiquitousItemDownloadingStatusCurrent))
            }

            let predicateMatchedAll = allItems.count { item in
                let name = item.url.lastPathComponent
                return predicate?.evaluate(with: [NSMetadataItemFSNameKey: name]) ?? true
            }
            let predicateMatchedConv = allItems.prefix(2500).count { item in
                let name = item.url.lastPathComponent
                return predicate?.evaluate(with: [NSMetadataItemFSNameKey: name]) ?? true
            }

            let clock = VirtualClock()
            var tracker = UbiquitousSmallFileScanner.DeltaTracker(area: area)
            let initialMatched = allItems.filter { item in
                predicate?.evaluate(with: [NSMetadataItemFSNameKey: item.url.lastPathComponent]) ?? true
            }
            // Initial DidFinishGathering pass:
            let initial = tracker.applyFull(initialMatched, now: clock.now)
            for url in initial.notDownloadedURLs { try? area.startDownloading(url) }

            let cpuStart = Self.processCPUTimeSeconds()
            let wallStart = CFAbsoluteTimeGetCurrent()
            var reloadCallbackFires = 0
            var totalKindsReloaded = 0
            var totalItemsScanned = 0

            // Simulate 200 conversation-only NSMetadataQueryDidUpdate events (1 changed conversation each).
            // With the filtered predicate, NSMetadataQuery delivers ZERO conversation updates; even if a fallback
            // full pass runs over predicate-matched results, DeltaTracker diffs and emits ZERO spurious reloads.
            for idx in 0 ..< 200 {
                let convItem = allItems[idx % 2500]
                let matchesPredicate = predicate?.evaluate(with: [NSMetadataItemFSNameKey: convItem.url.lastPathComponent]) ?? true
                guard matchesPredicate else { continue }
                totalItemsScanned += 1
                let parsed = tracker.applyDelta(added: [], changed: [convItem], removed: [], now: clock.now)
                for url in parsed.notDownloadedURLs { try? area.startDownloading(url) }
                if !parsed.affectedKinds.isEmpty {
                    reloadCallbackFires += 1
                    totalKindsReloaded += parsed.affectedKinds.count
                }
            }

            let wallMs = (CFAbsoluteTimeGetCurrent() - wallStart) * 1000
            let cpuMs = (Self.processCPUTimeSeconds() - cpuStart) * 1000
            print(
                "[HEAT-BENCH-C] small_file_200_conv_updates "
                    + "predicateMatchedAll=\(predicateMatchedAll)/\(allItems.count) "
                    + "predicateMatchedConv=\(predicateMatchedConv)/2500 "
                    + "totalItemsScanned=\(totalItemsScanned) "
                    + "reloadCallbacks=\(reloadCallbackFires) "
                    + "kindsReloaded=\(totalKindsReloaded) "
                    + "smallFileStartDownloads=\(downloadCalls.withLock { $0 }) "
                    + String(format: "cpuMs=%.2f wallMs=%.2f", cpuMs, wallMs),
            )
            #expect(predicateMatchedConv == 0, "small-file query predicate must match 0 of 2,500 conversations")
            #expect(predicateMatchedAll == 20, "small-file query predicate must match all 20 small files")
            #expect(reloadCallbackFires == 0 && totalKindsReloaded == 0, "zero spurious small-file reloads")
            #expect(downloadCalls.withLock { $0 } == 2, "only the 2 undownloaded small files requested once at gather")
        }

        // --- Benchmark D: ConversationDownloadFailures batch notification storm (500 failures) ---
        do {
            ConversationDownloadFailures.shared.install()
            ConversationDownloadFailures.shared.reset()
            defer { ConversationDownloadFailures.shared.reset() }

            let emitted = OSAllocatedUnfairLock(initialState: 0)
            let cancellable = ConversationDownloadFailures.shared.changed.sink {
                emitted.withLock { $0 += 1 }
            }
            defer { cancellable.cancel() }

            let requester = ConversationDownloadRequester(
                downloads: CountingDownloads(),
                now: { Date() },
                autoTick: false,
                label: "bench.heat.batch.\(UUID().uuidString)",
            )
            let batch = Dictionary(uniqueKeysWithValues: undownloaded.prefix(500).map { ($0, "你的设备未能连接服务器。") })

            let cpuStart = Self.processCPUTimeSeconds()
            let wallStart = CFAbsoluteTimeGetCurrent()
            requester.noteMetadataFailures(batch)
            await MainActor.run {}
            try await Task.sleep(for: .milliseconds(50))
            let wallMs = (CFAbsoluteTimeGetCurrent() - wallStart) * 1000
            let cpuMs = (Self.processCPUTimeSeconds() - cpuStart) * 1000
            let mainEmissions = emitted.withLock { $0 }
            print(
                "[HEAT-BENCH-D] download_failures_batch_500 "
                    + "mainChangedEmissions=\(mainEmissions) "
                    + String(format: "cpuMs=%.2f wallMs=%.2f", cpuMs, wallMs),
            )
            #expect(mainEmissions == 1, "500 batch failures must coalesce into 1 main-thread emission")
        }

        // --- Benchmark E: Opened failing conversation waitForDownload redundant MessageListView publishes + ColorfulShadowView ---
        await MainActor.run {
            let editor = RichEditorView()
            editor.layoutIfNeeded()
            print(
                "[HEAT-BENCH-E-UI] colorfulShadowAllocated=\(editor.colorfulShadow != nil) "
                    + "colorfulShadowInHierarchy=\(editor.colorfulShadow?.superview != nil) "
                    + "colorfulShadowSubviews=\(editor.colorfulShadow?.subviews.count ?? 0)",
            )
            #if !targetEnvironment(macCatalyst)
                if #available(iOS 26, *) {
                    #expect(editor.colorfulShadow == nil, "iOS 26+ glass card must not allocate hidden Metal ColorfulShadowView")
                }
            #endif
        }
        do {
            let origConfig = ConversationDownloadRequester.defaultConfiguration
            var fast = origConfig
            fast.failureRetryInterval = 60
            fast.rerequestInterval = 60
            ConversationDownloadRequester.defaultConfiguration = fast
            defer { ConversationDownloadRequester.defaultConfiguration = origConfig }

            let sandbox = try DataAreaSandbox("bench-opened-wait")
            defer { sandbox.finish() }
            let area = ICloudDataArea(
                rootURL: sandbox.container.appendingPathComponent("FlowDown", isDirectory: true),
                identity: DataAreaChooser.identity(token: DataAreaSandbox.tokenA),
                versions: FakeVersionProvider(),
                download: { _ in throw serverError },
            )
            try FileManager.default.createDirectory(at: area.conversationsURL, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: area.deletedURL, withIntermediateDirectories: true)
            sandbox.register(area)
            DataAreaRegistry.registerLocalState(sandbox.directories.local, forConversationsRoot: area.conversationsURL)
            let origRoot = FDConvSession.packageRoot
            FDConvSession.packageRoot = { area.conversationsURL }
            let cleanup: () async -> Void = {
                FDConvSession.packageRoot = origRoot
                await MainActor.run {
                    ConversationManager.shared.files.reset()
                    ConversationManager.shared.scanAll()
                }
            }

            let id = DataAreaFixtures.newId()
            await MainActor.run {
                ConversationManager.shared.files.made(
                    Conversation.inMemory(id: id, creation: Date(timeIntervalSince1970: 1_750_000_000)),
                    info: ConversationInfo(title: "Failing Open"),
                )
                ConversationManager.shared.scanAll()
            }
            let package = ConversationPackage.packageURL(
                root: area.conversationsURL,
                conversationId: id,
                creationMilliseconds: ConversationTimestamp.milliseconds(of: Date(timeIntervalSince1970: 1_750_000_000)),
            )
            _ = try DataAreaFixtures.placeholder(for: package)

            let session = await MainActor.run { ConversationSessionManager.shared.session(for: id) }
            await session.waitUntilOpen()

            let messagePublishes = OSAllocatedUnfairLock(initialState: 0)
            let loadStatePublishes = OSAllocatedUnfairLock(initialState: 0)
            let sub1 = session.messagesDidChange.dropFirst().sink { _ in messagePublishes.withLock { $0 += 1 } }
            let sub2 = session.loadState.dropFirst().sink { _ in loadStatePublishes.withLock { $0 += 1 } }
            defer {
                sub1.cancel()
                sub2.cancel()
            }

            // Wait 8 seconds after initial open: only the 1 transition (.downloading -> .downloadFailed) should publish!
            try await Task.sleep(for: .seconds(8))
            let msgCount = messagePublishes.withLock { $0 }
            let loadCount = loadStatePublishes.withLock { $0 }
            print(
                "[HEAT-BENCH-E] opened_failing_8s "
                    + "messagesDidChangePublishes=\(msgCount) "
                    + "loadStatePublishes=\(loadCount)",
            )
            #expect(msgCount <= 1, "unchanged download failure must not republish messagesDidChange repeatedly")
            #expect(loadCount <= 1)
            await MainActor.run {
                session.engine?.close()
                ConversationSessionManager.shared.invalidateSession(for: id)
            }
            await cleanup()
        }
    }
}
