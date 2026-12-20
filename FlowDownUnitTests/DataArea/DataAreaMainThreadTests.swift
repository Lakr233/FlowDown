import AppIntents
import Combine
@preconcurrency @testable import FlowDown
import Foundation
import os
@testable import Storage
import Testing
import UIKit

/// Step 3, commit 3.5 (Ato 5711 item 1): the main thread never waits on data-area files.
/// - All main UI flows (open, send/append, attachment save, rename/favourite, duplicate, watcher refresh, delete) run
///   with artificially slowed coordinated operations while `DataAreaQueue.forbidsMainThreadWaits` is enabled, keeping the
///   main queue responsive and still delivering every result.
/// - Launch does not wait for `DataAreaSetup.run` (delayed `format.json` download): the list shows its loading indicator
///   until ready and then fills in, and links and intents arriving before ready are queued and run once ready.
/// - Any remaining main-thread wait over 100 ms logs its operation name and duration (`timingMainThreadWait`).
/// Every test ends with `DataAreaSandbox.finish`, which scans the data area for stray files.
@Suite(.serialized, .globalAppState)
struct DataAreaMainThreadTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    typealias F = DataAreaFixtures
    typealias S = FDConvSessionTests
    typealias Script = FDConvSessionTests.Script

    // MARK: Main-Queue Responsiveness Monitor

    /// Pings the main queue from a background queue every `interval` seconds and records the latency distribution.
    private final class MainQueuePingMonitor: @unchecked Sendable {
        struct Stats {
            let count: Int
            let maxLatency: TimeInterval
            let medianLatency: TimeInterval
            /// Worst latency after trimming isolated host-VM preemption spikes (at most 1 tick or 5% of ticks).
            let trimmedMaxLatency: TimeInterval
        }

        private let queue = DispatchQueue(label: "wiki.qaq.flowdown.test.main-ping", qos: .userInitiated)
        private let state = OSAllocatedUnfairLock(initialState: State())

        private struct State {
            var stopped = false
            var latencies: [TimeInterval] = []
        }

        func start(interval: TimeInterval = 0.02) {
            queue.async { [self] in
                while !state.withLock({ $0.stopped }) {
                    let sent = DispatchTime.now().uptimeNanoseconds
                    let done = DispatchSemaphore(value: 0)
                    DispatchQueue.main.async {
                        let elapsed = TimeInterval(DispatchTime.now().uptimeNanoseconds - sent) / 1_000_000_000
                        self.state.withLock {
                            $0.latencies.append(elapsed)
                        }
                        done.signal()
                    }
                    _ = done.wait(timeout: .now() + .seconds(5))
                    Thread.sleep(forTimeInterval: interval)
                }
            }
        }

        func stop() -> Stats {
            state.withLock { $0.stopped = true }
            queue.sync {}
            return state.withLock { state in
                let sorted = state.latencies.sorted()
                guard let maxLatency = sorted.last else {
                    return Stats(count: 0, maxLatency: 0, medianLatency: 0, trimmedMaxLatency: 0)
                }
                let medianLatency = sorted[sorted.count / 2]
                let dropped = sorted.count >= 5 ? max(1, sorted.count / 20) : 0
                let trimmedIndex = max(0, sorted.count - 1 - dropped)
                return Stats(
                    count: sorted.count,
                    maxLatency: maxLatency,
                    medianLatency: medianLatency,
                    trimmedMaxLatency: sorted[trimmedIndex],
                )
            }
        }
    }

    private static func measureMain(_ work: () -> Void) -> TimeInterval {
        let start = DispatchTime.now().uptimeNanoseconds
        work()
        return TimeInterval(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000_000
    }

    /// The conversation as shown in `ConversationManager.shared.conversations`.
    @MainActor
    private static func listed(_ id: Conversation.ID) -> Conversation? {
        ConversationManager.shared.conversations.value.lazy.map(\.value).first { $0.id == id }
    }

    // MARK: 1. Slowed Data-Area UI Flows

    @Test @MainActor
    func `slowed data area never blocks the main thread across open, send, attachment, edit, duplicate, watcher and delete`() async throws {
        let sandbox = try DataAreaSandbox("main-thread-flows")
        defer { sandbox.finish() }
        let area = try ConvArea.area(sandbox)
        let root = area.conversationsURL

        let manager = ConversationManager.shared
        let modelManager = ModelManager.shared
        let model = CloudModel(
            deviceId: Storage.deviceId, model_identifier: "gpt-4.1", endpoint: KWWKParity.endpoint, token: KWWKParity.token,
            bodyFields: "", context: .medium_64k, capabilities: [.tool, .visual], response_format: .chatCompletions,
        )
        modelManager.insertCloudModel(model)

        let originalSource = FDConvSession.packageRootSource
        let originalSwitch = ConversationSessionManager.usesConversationFile
        let originalForbids = DataAreaQueue.forbidsMainThreadWaits
        let originalDelay = DataAreaFiles.coordinationDelay
        let originalProbe = DataAreaFiles.threadProbe
        let originalGuide = ConversationManager.shouldShowGuideMessage
        let probe = DataAreaNotes<Bool>()

        FDConvSession.packageRootSource = .init(resolve: { root }, state: { .ready(root) })
        ConversationSessionManager.usesConversationFile = { true }
        ConversationManager.shouldShowGuideMessage = false
        DataAreaQueue.forbidsMainThreadWaits = true
        DataAreaFiles.coordinationDelay = 0.35
        DataAreaFiles.threadProbe = { probe.add($0) }

        let monitor = MainQueuePingMonitor()
        var createdIds: [Conversation.ID] = []
        defer {
            _ = monitor.stop()
            DataAreaFiles.coordinationDelay = originalDelay
            DataAreaFiles.threadProbe = originalProbe
            DataAreaQueue.forbidsMainThreadWaits = originalForbids
            for id in createdIds {
                ConversationDataAreaSessionTests.close(id)
                try? DataAreaQueue.conversation(id).run {}
            }
            ConversationSessionManager.usesConversationFile = originalSwitch
            ConversationManager.shouldShowGuideMessage = originalGuide
            FDConvSession.packageRootSource = originalSource
            manager.files.reset()
            manager.scanAll()
            modelManager.removeCloudModel(identifier: model.id)
        }

        let png = FDConvGeneratedImageTests.png(11)
        let editorStorage = TemporaryStorage(id: "slow-ui-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: editorStorage.storageDir) }
        let attachment = try #require(await RichEditorView.Object.Attachment.makeImageAttachment(data: png, storage: editorStorage))

        monitor.start()

        // 1. Create and open a conversation: main thread returns immediately while the package opens off-main.
        var created: Conversation?
        let createElapsed = Self.measureMain {
            created = manager.createNewConversation {
                $0.update(\.title, to: "Slow Area")
                $0.update(\.modelId, to: model.id)
                $0.update(\.shouldAutoRename, to: false)
            }
        }
        let conversation = try #require(created)
        let id = conversation.id
        createdIds.append(id)
        #expect(createElapsed < 0.2, "createNewConversation waited \(createElapsed)s on main")

        var session: ConversationSession?
        let openElapsed = Self.measureMain {
            session = ConversationSessionManager.shared.session(for: id)
        }
        let activeSession = try #require(session)
        #expect(openElapsed < 0.2, "session(for:) waited \(openElapsed)s on main")
        #expect(activeSession.engine?.isOpening == true, "opening runs off the main thread under slow coordination")
        await activeSession.waitUntilOpen()

        let engine = try #require(activeSession.engine)
        #expect(engine.openError == nil)
        let watcher = try #require(engine.watcher)
        #expect(watcher.presentedItemOperationQueue !== OperationQueue.main)
        #expect(watcher.presentedItemOperationQueue.maxConcurrentOperationCount == 1)

        // 2. Send a turn with an image attachment: attachment save + turn append + flush all run off-main.
        let script = Script([.stream(Script.text("Saw the picture."))])
        engine.httpClient = script
        activeSession.models.chat = model.id
        let sendDone = ConvTest.Flag()
        let sendStartElapsed = Self.measureMain {
            activeSession.doInfere(
                modelID: model.id,
                inputObject: .init(text: "Describe this image.", attachments: [attachment], options: [.tools: .bool(false)]),
            ) { sendDone.value = true }
        }
        #expect(sendStartElapsed < 0.2, "doInfere waited \(sendStartElapsed)s on main")
        try await ConvTest.waitUntil(timeout: .seconds(30)) { sendDone.value }
        try await DataAreaQueue.conversation(id).perform {}

        let userRow = try #require(activeSession.messages.first { $0.role == .user && $0.document == "Describe this image." })
        #expect(activeSession.attachments(for: userRow.objectId).count == 1)
        #expect(activeSession.messages.last { $0.role == .assistant }?.document == "Saw the picture.")
        let package = engine.store.packageURL
        let attachmentsDir = package.appendingPathComponent(ConversationFileFormat.attachmentsDirectoryName, isDirectory: true)
        let storedFiles = (try? FileManager.default.contentsOfDirectory(atPath: attachmentsDir.path)) ?? []
        #expect(!storedFiles.isEmpty, "attachment bytes were written into the package")

        // 3. Rename, icon, and favourite (commit-3 info writes): main thread returns immediately; file gets records.
        let editElapsed = Self.measureMain {
            manager.editConversation(identifier: id) {
                $0.update(\.title, to: "Slow Renamed")
                $0.update(\.icon, to: ConversationIcon.data(emoji: "🦊"))
                $0.update(\.isFavorite, to: true)
            }
        }
        #expect(editElapsed < 0.2, "editConversation waited \(editElapsed)s on main")
        #expect(Self.listed(id)?.title == "Slow Renamed" && Self.listed(id)?.isFavorite == true)
        try await DataAreaQueue.conversation(id).perform {}
        let afterEdit = try await DataAreaQueue.conversation(id).perform { try ConvArea.contents(package) }
        #expect(ConversationInfo(contents: afterEdit) == ConversationInfo(title: "Slow Renamed", icon: .emoji("🦊"), isFavorite: true, autoRename: false))

        // 4. Duplicate: copy package is built off-main on the queues; copy appears immediately in the list.
        var copyId: Conversation.ID?
        let duplicateElapsed = Self.measureMain {
            copyId = manager.duplicateConversation(identifier: id)
        }
        let duplicated = try #require(copyId)
        createdIds.append(duplicated)
        #expect(duplicateElapsed < 0.2, "duplicateConversation waited \(duplicateElapsed)s on main")
        #expect(Self.listed(duplicated)?.title == String(localized: "Slow Renamed Copy"))
        try await DataAreaQueue.conversation(duplicated).perform {}
        let copyCreation = try #require(Self.listed(duplicated)?.creation)
        let copyPackage = FDConvStore.packageURL(conversationId: duplicated, creation: copyCreation, root: root)
        #expect(F.exists(copyPackage), "duplicate package arrived on disk")

        // 5. Package watcher refresh: another device appends a turn and title off-main under slow coordination.
        let jsonl = ConversationPackage.jsonlURL(package: package)
        let leaf = engine.store.activeLeafId
        let nowMs = ConversationTimestamp.milliseconds(of: Date()) + 2000
        let foreignTurn = ConvArea.user(FDConvStore.newId(), parent: leaf, ms: nowMs, text: "From another device")
        let foreignTitle = ConversationEntry(
            id: FDConvStore.newId(), parentId: foreignTurn.id, timestamp: ConversationTimestamp.string(milliseconds: nowMs + 1),
            body: .sessionInfo(name: "Watcher Title"),
        )
        try await ConvTest.runOffMain {
            try DataAreaFiles.append(foreignTurn, to: jsonl)
            try DataAreaFiles.append(foreignTitle, to: jsonl)
        }
        try await ConvTest.waitUntil(timeout: .seconds(20)) { engine.store.tree.entry(id: foreignTitle.id) != nil }
        try await ConvTest.waitUntil(timeout: .seconds(5)) { Self.listed(id)?.title == "Watcher Title" }
        #expect(activeSession.messages.contains { $0.role == .user && $0.document.contains("From another device") })

        // 6. Delete: returns immediately without waiting for slow coordinated marker write or package removal.
        let deleteElapsed = Self.measureMain {
            manager.deleteConversation(identifier: id)
            manager.deleteConversation(identifier: duplicated)
        }
        #expect(deleteElapsed < 0.2, "deleteConversation waited \(deleteElapsed)s on main")
        #expect(Self.listed(id) == nil && Self.listed(duplicated) == nil)
        try await DataAreaQueue.conversation(id).perform {}
        try await DataAreaQueue.conversation(duplicated).perform {}
        #expect(!F.exists(package) && !F.exists(copyPackage))
        #expect(F.exists(ConversationDeletion.markerURL(root: root, conversationId: id)))
        #expect(F.exists(ConversationDeletion.markerURL(root: root, conversationId: duplicated)))

        let stats = monitor.stop()
        #expect(stats.count >= 5, "ping monitor ticked during slowed I/O (\(stats.count))")
        #expect(stats.medianLatency < 0.10, "main queue median latency \(stats.medianLatency)s during 0.35s coordinated operations")
        #expect(stats.trimmedMaxLatency < 0.30, "main queue stalled (p95 \(stats.trimmedMaxLatency)s, max \(stats.maxLatency)s) during 0.35s coordinated operations")
        #expect(probe.all.count >= 10, "coordinated operations actually ran (\(probe.all.count))")
        #expect(!probe.all.contains(true), "no coordinated operation ran on the main thread")
    }

    // MARK: 2. Delayed Launch (format.json Not Downloaded)

    @Test @MainActor
    func `delayed launch prepare returns immediately, shows list loading then fills, and runs queued link and intent`() async throws {
        let sandbox = try DataAreaSandbox("delayed-launch")
        defer { sandbox.finish() }

        let areaRoot = sandbox.container.appendingPathComponent("FlowDown", isDirectory: true)
        let conversationsURL = areaRoot.appendingPathComponent("Conversations", isDirectory: true)
        try FileManager.default.createDirectory(at: conversationsURL, withIntermediateDirectories: true)

        // Seed format.json as an undownloaded iCloud placeholder so DataAreaFormat.prepare polls until it arrives.
        let formatURL = areaRoot.appendingPathComponent(DataAreaFormat.fileName, isDirectory: false)
        let formatPlaceholder = try F.placeholder(for: formatURL)

        // Seed two row-less 6.0 conversations inside the data area.
        let conv1 = F.newId()
        let msg1 = F.newId()
        let ms1 = F.creationMs + 10_000
        var file1 = try F.jsonl(id: conv1, entries: [], creationMs: ms1)
        file1 = try ConversationFileWriter.appending(ConvArea.user(msg1, parent: nil, ms: ms1 + 1, text: "Hello from iCloud"), to: file1)
        for (index, record) in ConversationInfo(title: "Launched From iCloud").records(parentId: msg1).enumerated() {
            let entry = ConversationEntry(
                id: record.id, parentId: msg1, timestamp: ConversationTimestamp.string(milliseconds: ms1 + 2 + Int64(index)),
                body: record.body,
            )
            file1 = try ConversationFileWriter.appending(entry, to: file1)
        }
        try ConversationPackage.write(jsonl: file1, attachments: [:], to: ConversationPackage.packageURL(root: conversationsURL, conversationId: conv1, creationMilliseconds: ms1))

        let conv2 = F.newId()
        let ms2 = F.creationMs + 11_000
        var file2 = try F.jsonl(id: conv2, entries: [], creationMs: ms2)
        for (index, record) in ConversationInfo(title: "Queued Intent Target").records(parentId: nil).enumerated() {
            let entry = ConversationEntry(
                id: record.id, parentId: nil, timestamp: ConversationTimestamp.string(milliseconds: ms2 + 1 + Int64(index)),
                body: record.body,
            )
            file2 = try ConversationFileWriter.appending(entry, to: file2)
        }
        try ConversationPackage.write(jsonl: file2, attachments: [:], to: ConversationPackage.packageURL(root: conversationsURL, conversationId: conv2, creationMilliseconds: ms2))

        final class LaunchBox: @unchecked Sendable {
            let lock = NSLock()
            let setupQueue = DispatchQueue(label: "wiki.qaq.flowdown.test.delayed-launch", qos: .userInitiated)
            var area: (any DataArea)?
            var opened: URL?
            var failed = false
        }
        let launchBox = LaunchBox()
        let environment = sandbox.environment(iCloud: true, syncEnabled: true)
        let directories = sandbox.directories
        let prepareOnce: @Sendable () throws -> URL = {
            if let url = launchBox.lock.withLock({ launchBox.opened }) { return url }
            return try DataAreaQueue.offMain("open the test data area") {
                try launchBox.setupQueue.sync {
                    if let url = launchBox.lock.withLock({ launchBox.opened }) { return url }
                    do {
                        let result = try DataAreaSetup.run(environment: environment, directories: directories, post: false, formatDownloadWait: 5)
                        launchBox.lock.withLock {
                            launchBox.area = result.area
                            launchBox.opened = result.area.conversationsURL
                        }
                        return result.area.conversationsURL
                    } catch {
                        launchBox.lock.withLock { launchBox.failed = true }
                        throw error
                    }
                }
            }
        }

        let manager = ConversationManager.shared
        let originalSource = FDConvSession.packageRootSource
        let originalSwitch = ConversationSessionManager.usesConversationFile
        let originalPrepare = ConversationManager.prepareDataAreaAtLaunch
        let originalForbids = DataAreaQueue.forbidsMainThreadWaits

        FDConvSession.packageRootSource = .init(
            resolve: prepareOnce,
            state: {
                launchBox.lock.withLock {
                    if let url = launchBox.opened { return .ready(url) }
                    return launchBox.failed ? .unavailable : .opening
                }
            },
        )
        ConversationSessionManager.usesConversationFile = { true }
        ConversationManager.prepareDataAreaAtLaunch = { _ = try prepareOnce() }
        DataAreaQueue.forbidsMainThreadWaits = true
        manager.files.reset()
        ChatSelection.shared.select(.none)

        let monitor = MainQueuePingMonitor()
        defer {
            _ = monitor.stop()
            // Ensure format.json is unblocked and any in-flight setup finishes before tracking and cleanup.
            if FileManager.default.fileExists(atPath: formatPlaceholder.path) {
                try? Data(#"{"version":1}"#.utf8).write(to: formatURL, options: .atomic)
                try? FileManager.default.removeItem(at: formatPlaceholder)
            }
            launchBox.setupQueue.sync {}
            if let area = launchBox.lock.withLock({ launchBox.area }) { sandbox.track(area) }
            DataAreaQueue.forbidsMainThreadWaits = originalForbids
            ConversationDataAreaSessionTests.close(conv1)
            ConversationDataAreaSessionTests.close(conv2)
            try? DataAreaQueue.conversation(conv1).run {}
            try? DataAreaQueue.conversation(conv2).run {}
            manager.setRichEditorObject(identifier: conv2, nil)
            ConversationManager.prepareDataAreaAtLaunch = originalPrepare
            ConversationSessionManager.usesConversationFile = originalSwitch
            FDConvSession.packageRootSource = originalSource
            manager.files.activeReconciler?.stopAndWait()
            manager.files.reset()
            manager.scanAll()
        }

        monitor.start()

        // Launch starts off-main and returns without waiting for format.json.
        let launchElapsed = Self.measureMain {
            ConversationManager.listConversationFilesAtLaunch()
        }
        #expect(launchElapsed < 0.1, "listConversationFilesAtLaunch waited \(launchElapsed)s on main")
        #expect(manager.isListingConversationFiles)
        #expect(FDConvSession.rootState() == .opening)

        // The conversation list shows its loading indicator without blocking or creating a placeholder chat.
        var selectionView: ConversationSelectionView?
        let listInitElapsed = Self.measureMain {
            selectionView = ConversationSelectionView()
        }
        let listView = try #require(selectionView)
        #expect(listInitElapsed < 0.1, "ConversationSelectionView.init waited \(listInitElapsed)s on main")
        #expect(listView.loadingIndicator.isAnimating, "list shows loading state while data area prepares")
        #expect(listView.dataSource.snapshot().numberOfItems == 0)

        // Queue a conversation+message link and an AppIntent while format.json is still not downloaded.
        let linkElapsed = Self.measureMain {
            FlowDownLinkRouter.open(ConversationLink.Target(conversationID: conv1, messageID: msg1), referencingView: nil)
        }
        #expect(linkElapsed < 0.1, "FlowDownLinkRouter.open waited \(linkElapsed)s on main")

        let fillIntent = STTest.make(FillConversationMessageIntent()) {
            $0.conversation = ShortcutsEntities.ConversationEntity(id: conv2, title: "Queued Intent Target")
            $0.text = "Queued before data area ready"
        }
        let intentTask = Task { _ = try await fillIntent.perform() }

        // Keep format.json undownloaded for 350 ms; main thread stays responsive and work stays queued.
        try await Task.sleep(for: .milliseconds(350))
        #expect(manager.isListingConversationFiles, "still waiting for format.json download")
        #expect(listView.loadingIndicator.isAnimating)
        #expect(ChatSelection.shared.latestSelection == .none, "link stays queued until listing completes")
        #expect(manager.getRichEditorObject(identifier: conv2) == nil, "intent stays queued until listing completes")

        // Observe selection synchronously so we capture pendingFocus before MainController's async main-queue hop consumes it.
        var capturedFocus: Message.ID?
        let focusObserver = ChatSelection.shared.selection.sink { selection in
            if selection.identifier == conv1, capturedFocus == nil {
                capturedFocus = FlowDownLinkRouter.takePendingFocus(for: conv1)
            }
        }
        defer { focusObserver.cancel() }

        // Deliver format.json (simulate iCloud finishing the download).
        try Data(#"{"version":1}"#.utf8).write(to: formatURL, options: .atomic)
        try FileManager.default.removeItem(at: formatPlaceholder)

        await manager.conversationFilesListed()
        #expect(!manager.isListingConversationFiles)
        if case let .ready(readyRoot) = FDConvSession.rootState() {
            #expect(readyRoot.standardizedFileURL == conversationsURL.standardizedFileURL)
        } else {
            Issue.record("expected ready root after format.json arrived, got \(FDConvSession.rootState())")
        }

        // The list stops loading and fills with both data-area conversations.
        try await ConvTest.waitUntil(timeout: .seconds(5)) {
            !listView.loadingIndicator.isAnimating && Set(listView.dataSource.snapshot().itemIdentifiers).isSuperset(of: [conv1, conv2])
        }

        // The queued link opens conv1 and focuses msg1 once conv1's file finishes opening off-main.
        try await ConvTest.waitUntil(timeout: .seconds(10)) { ChatSelection.shared.latestSelection.identifier == conv1 }
        #expect((capturedFocus ?? FlowDownLinkRouter.takePendingFocus(for: conv1)) == msg1)

        // The queued intent completes and fills conv2's editor draft.
        try await intentTask.value
        #expect(manager.getRichEditorObject(identifier: conv2)?.text == "Queued before data area ready")

        let stats = monitor.stop()
        #expect(stats.count >= 5, "ping monitor ticked during delayed launch (\(stats.count))")
        #expect(stats.medianLatency < 0.10, "main queue median latency \(stats.medianLatency)s during delayed launch")
        #expect(stats.trimmedMaxLatency < 0.25, "main queue stalled (p95 \(stats.trimmedMaxLatency)s, max \(stats.maxLatency)s) during delayed launch")
    }

    // MARK: 3. Slow-Wait Log

    @Test @MainActor
    func `slow main-thread wait over 100 ms logs its operation name and duration`() async throws {
        let sandbox = try DataAreaSandbox("slow-wait-log")
        defer { sandbox.finish() }
        let area = try ConvArea.area(sandbox)
        let root = area.conversationsURL

        let recorded = DataAreaNotes<(name: String, seconds: TimeInterval)>()
        let originalObserver = DataAreaQueue.slowMainThreadWaitObserver
        let originalThreshold = DataAreaQueue.slowMainThreadWait
        let originalForbids = DataAreaQueue.forbidsMainThreadWaits
        let originalHook = FDConvStore.beforePendingDeletionWrite
        let originalSource = FDConvSession.packageRootSource
        let originalSwitch = ConversationSessionManager.usesConversationFile

        DataAreaQueue.slowMainThreadWait = 0.1
        DataAreaQueue.slowMainThreadWaitObserver = { name, seconds in recorded.add((name, seconds)) }
        FDConvSession.packageRootSource = .init(resolve: { root }, state: { .ready(root) })
        ConversationSessionManager.usesConversationFile = { true }

        let manager = ConversationManager.shared
        defer {
            DataAreaQueue.slowMainThreadWaitObserver = originalObserver
            DataAreaQueue.slowMainThreadWait = originalThreshold
            DataAreaQueue.forbidsMainThreadWaits = originalForbids
            FDConvStore.beforePendingDeletionWrite = originalHook
            ConversationSessionManager.usesConversationFile = originalSwitch
            FDConvSession.packageRootSource = originalSource
            manager.files.reset()
            manager.scanAll()
        }

        // Fast main-thread wait (< 100 ms) does not fire the log.
        DataAreaQueue.timingMainThreadWait("fast local op") {}
        #expect(recorded.all.isEmpty)

        // Slow wait on the real remaining main-thread file path (pending-deletions local write in delete).
        DataAreaQueue.forbidsMainThreadWaits = true
        let conversation = manager.createNewConversation { $0.update(\.title, to: "Slow Delete Log") }
        let id = conversation.id
        await ConversationSessionManager.shared.session(for: id).waitUntilOpen()
        FDConvStore.beforePendingDeletionWrite = { Thread.sleep(forTimeInterval: 0.14) }
        manager.deleteConversation(identifier: id)
        FDConvStore.beforePendingDeletionWrite = nil
        try await DataAreaQueue.conversation(id).perform {}

        let deleteLog = try #require(recorded.all.first { $0.name == "list conversation \(id.lowercased()) for deletion" })
        #expect(deleteLog.seconds >= 0.1, "logged duration was \(deleteLog.seconds)s")

        // Slow wait through DataAreaQueue.run on main (for any unrefactored path when forbidsMainThreadWaits is off).
        DataAreaQueue.forbidsMainThreadWaits = false
        try DataAreaQueue.shared.run("slow test file op") { Thread.sleep(forTimeInterval: 0.14) }
        let queueLog = try #require(recorded.all.first { $0.name == "slow test file op" })
        #expect(queueLog.seconds >= 0.1, "logged duration was \(queueLog.seconds)s")
    }
}
