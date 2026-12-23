#if !targetEnvironment(macCatalyst)
    import Combine
    @testable import FlowDown
    import Foundation
    import os
    @testable import Storage
    import Testing
    import UIKit

    /// What the app reads again each time it comes to the front.
    @Suite(.serialized, .globalAppState)
    struct ForegroundRefreshTests {
        init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

        typealias F = DataAreaFixtures

        /// A Keychain that notes which reads came on the main thread.
        final class CountingKeychain: KeychainBackend, @unchecked Sendable {
            private let base = FakeKeychainBackend()
            private let queues = OSAllocatedUnfairLock<[String]>(initialState: [])
            /// The queue of every read, in order.
            var reads: [String] { queues.withLock { $0 } }
            func read(service: String, account: String, synchronizable: Bool) -> Result<Data?, KeychainError> {
                let queue = Thread.isMainThread ? "main" : ConversationWorkPaceTests.queueLabel()
                queues.withLock { $0.append(queue) }
                return base.read(service: service, account: account, synchronizable: synchronizable)
            }

            func write(_ data: Data, service: String, account: String, synchronizable: Bool, accessible: String) -> Result<Void, KeychainError> {
                base.write(data, service: service, account: account, synchronizable: synchronizable, accessible: accessible)
            }

            func delete(service: String, account: String, synchronizable: Bool) -> Result<Void, KeychainError> {
                base.delete(service: service, account: account, synchronizable: synchronizable)
            }

            func deleteAll(service: String, synchronizable: Bool) -> Result<Void, KeychainError> { base.deleteAll(service: service, synchronizable: synchronizable) }
        }

        @Test @MainActor
        func `coming to the front with nothing changed reads each key once, off the main thread, and publishes nothing`() async throws {
            let device = try FilesRequestTests.Device("foreground-keys")
            do { try await Self.comeToTheFront(device) } catch {
                await device.finish()
                throw error
            }
            await device.finish()
        }

        @MainActor
        private static func comeToTheFront(_ device: FilesRequestTests.Device) async throws {
            try await device.launch()
            let models = ModelManager.shared
            let keychain = CountingKeychain()
            let secrets = SecretStore(backend: keychain)
            await SmallFilesCoordinator.shared.activate(area: device.area, secretStore: secrets, scanner: AskedSmallFiles())
            let added = (0 ..< 20).map { number in
                CloudModel(deviceId: Storage.deviceId, model_identifier: "model-\(number)", endpoint: "https://api.example.com/v1/chat/completions", token: "token-\(number)")
            }
            for model in added { models.insertCloudModel(model) }
            await models.waitForPendingCloudModelWrites()
            await SmallFilesCoordinator.shared.reloadNow()
            await settle()
            #expect(models.cloudModels.value.count == 20 && models.cloudModels.value.allSatisfy { !$0.token.isEmpty })

            let published = OSAllocatedUnfairLock(initialState: 0)
            let subscription = models.cloudModels.dropFirst().sink { _ in published.withLock { $0 += 1 } }
            for time in 1 ... 2 {
                let before = (reads: keychain.reads.count, published: published.withLock { $0 })
                SmallFilesCoordinator.shared.handleForeground()
                await settle()
                // The app's export and the copy for Files read the keys of the models added above on queues of their own,
                // up to seconds later. Coming to the front causes neither while nothing is published.
                let reads = keychain.reads.dropFirst(before.reads).filter { $0 == "main" || $0.hasPrefix("wiki.qaq.flowdown.small-files") }
                let sent = published.withLock { $0 } - before.published
                let queues = Dictionary(grouping: reads) { $0 }.mapValues(\.count)
                print("COUNT to the front, time \(time): \(reads.count) Keychain reads for 20 models, by queue \(queues), models published \(sent) times")
                #expect(reads.count == 20 && !reads.contains("main"), "\(reads.count) reads: \(queues)")
                #expect(sent == 0, "the models were published \(sent) times")
            }

            // Control: a key that came meanwhile is shown.
            let id = added[0].objectId
            var changed = try #require(secrets.readModelSecret(for: id))
            changed.token = "came-later"
            try secrets.writeModelSecret(changed, for: id)
            SmallFilesCoordinator.shared.handleForeground()
            try await ConvTest.waitUntil(timeout: .seconds(60)) { models.cloudModels.value.first { $0.objectId == id }?.token == "came-later" }
            withExtendedLifetime(subscription) {}
        }

        /// Past everything handed to the queues and to the main thread.
        @MainActor
        private static func settle() async {
            await DataAreaQueue.drainAllQueues()
            await AppDataArea.mainTurns()
        }

        /// Finds changes only when asked: a watcher would find the files the test made at a moment of its own.
        final class AskedSmallFiles: SmallFileScanner, @unchecked Sendable {
            private let onChange = OSAllocatedUnfairLock<(@Sendable (Set<SmallFileKind>) -> Void)?>(initialState: nil)
            func start(onChange: @escaping @Sendable (Set<SmallFileKind>) -> Void) { self.onChange.withLock { $0 = onChange } }
            func triggerScan(kinds: Set<SmallFileKind>) { onChange.withLock { $0 }?(kinds) }
            func stop() { onChange.withLock { $0 = nil } }
        }

        /// Counts how often it is asked for missed changes.
        final class AskedScanner: DataAreaPackageScanner, @unchecked Sendable {
            private let base: ConversationIndexTests.FakeScanner
            private let count = OSAllocatedUnfairLock(initialState: 0)
            var asked: Int { count.withLock { $0 } }
            init(_ base: ConversationIndexTests.FakeScanner) { self.base = base }
            func scan() -> DataAreaDiscovery { base.scan() }
            func start(onUpdate: @escaping @Sendable (DataAreaDiscovery) -> Void, onDelta: @escaping @Sendable (DataAreaDelta) -> Void) {
                base.start(onUpdate: onUpdate, onDelta: onDelta)
            }

            func triggerScan() { base.triggerScan() }
            func checkForChanges() { count.withLock { $0 += 1 } }
            func stop() { base.stop() }
        }

        @Test @MainActor
        func `a window that becomes active again and again does not look through all conversations each time`() async throws {
            try await ConversationWorkPaceTests.withAppArea("activation") { area, scanner in
                try IncrementalConversationListTests.write(F.newId(), title: "Here", ms: F.creationMs, root: area.conversationsURL)
                let asked = AskedScanner(scanner)
                ConversationManager.makePackageScanner = { _ in asked }
                try await ConversationWorkPaceTests.launch(area, scanner, listing: 1)
                let savedClock = ConversationManager.missedChangesClock
                defer { ConversationManager.missedChangesClock = savedClock }
                var now = ContinuousClock.now - .seconds(120)
                ConversationManager.missedChangesClock = { now }
                let center = NotificationCenter.default
                func becomeActive() { center.post(name: UIApplication.didBecomeActiveNotification, object: nil) }
                func leaveAndComeBack() {
                    center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
                    center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
                    becomeActive()
                }
                leaveAndComeBack()
                let first = asked.asked
                #expect(first == 1, "control: after the background it looks")
                for _ in 0 ..< 5 { becomeActive() }
                #expect(asked.asked == first, "\(asked.asked - first) looks for five activations")
                now += .seconds(59)
                becomeActive()
                #expect(asked.asked == first, "it looked before the minute was over")
                now += .seconds(1)
                becomeActive()
                #expect(asked.asked == first + 1, "after a minute it looks again")
                leaveAndComeBack()
                #expect(asked.asked == first + 2, "after the background it looks at once")
            }
        }

        @Test
        func `iCloud's listing with nothing new does not compare every conversation again`() async throws {
            let sandbox = try DataAreaSandbox("settled")
            defer { sandbox.finish() }
            let area = try ConvArea.iCloudArea(sandbox, downloads: DataAreaNotes<String>())
            for number in 0 ..< 3 {
                try ConversationIndexTests.writeConversation(
                    id: F.newId(), title: "Number \(number)", messages: [("u\(number)", "user", "question")], creationMs: F.creationMs + Int64(number) * 1000, root: area.conversationsURL,
                )
            }
            func disk() -> DataAreaDiscovery { LocalDirectoryPackageScanner.scanDirectories(conversationsURL: area.conversationsURL, deletedURL: area.deletedURL) }
            let index = try ConversationIndex(fileURL: ConversationIndex.defaultFileURL(for: area), rootIdentity: area.identity)
            defer { index.close() }
            let scanner = ConversationIndexTests.FakeScanner(disk())
            let reconciler = ConversationIndexReconciler(area: area, index: index, scanner: scanner)
            reconciler.start(initialFullBuild: true)
            // The start, then the first pass, which the start puts on the queue.
            await reconciler.drain()
            await reconciler.drain()
            let first = reconciler.fullPassCount
            for _ in 0 ..< 3 { scanner.push(disk()) }
            await reconciler.drain()
            print("COUNT iCloud listed the same three times: \(reconciler.fullPassCount - first) passes over every conversation")
            #expect(reconciler.fullPassCount == first, "\(reconciler.fullPassCount - first) passes for three listings with nothing new")

            // Control: what is new is taken, and after a change of one conversation the next listing is compared again.
            let new = F.newId()
            let package = try ConversationIndexTests.writeConversation(id: new, title: "New", messages: [("n", "user", "question")], creationMs: F.creationMs + 9000, root: area.conversationsURL)
            scanner.push(disk())
            await reconciler.drain()
            #expect(try index.entry(id: new) != nil && reconciler.fullPassCount == first + 1)
            reconciler.reconcilePackage(at: package)
            scanner.push(disk())
            await reconciler.drain()
            #expect(reconciler.fullPassCount == first + 2)
            await reconciler.stopAndWaitAsync()
        }

        @Test
        func `an icon picture that arrives after its conversation is shown though iCloud lists nothing new`() async throws {
            let sandbox = try DataAreaSandbox("late-icon")
            defer { sandbox.finish() }
            let downloads = DataAreaNotes<String>()
            let area = try ConvArea.iCloudArea(sandbox, downloads: downloads)
            let id = F.newId()
            let bytes = FDConvGeneratedImageTests.png(3)
            let name = ConversationAttachmentFile.fileName(for: bytes, type: ConversationAttachmentFile.detectType(bytes))
            let package = try ConversationIndexTests.writeConversation(
                id: id, title: "Icon", icon: .attachment(name), messages: [("u", "user", "question")], creationMs: F.creationMs, root: area.conversationsURL,
            )
            try ConversationIndexTests.writeConversation(id: F.newId(), title: "Other", messages: [("o", "user", "question")], creationMs: F.creationMs + 1000, root: area.conversationsURL)
            let picture = ConversationPackage.attachmentURL(package: package, fileName: name)
            let placeholder = try F.placeholder(for: picture)
            func disk() -> DataAreaDiscovery { LocalDirectoryPackageScanner.scanDirectories(conversationsURL: area.conversationsURL, deletedURL: area.deletedURL) }
            let index = try ConversationIndex(fileURL: ConversationIndex.defaultFileURL(for: area), rootIdentity: area.identity)
            defer { index.close() }
            let scanner = ConversationIndexTests.FakeScanner(disk())
            let reconciler = ConversationIndexReconciler(area: area, index: index, scanner: scanner)
            reconciler.start(initialFullBuild: true)
            await reconciler.drain()
            await reconciler.drain()
            let first = reconciler.fullPassCount

            let messages = ConversationPackage.jsonlURL(package: package).path
            let reads = OSAllocatedUnfairLock(initialState: 0)
            let savedProbe = DataAreaFiles.accessProbe
            defer { DataAreaFiles.accessProbe = savedProbe }
            DataAreaFiles.accessProbe = { url in
                if url.path == messages || url.path == package.path { reads.withLock { $0 += 1 } }
            }
            let asked = downloads.all.count { $0 == name }
            for _ in 0 ..< 3 { scanner.push(disk()) }
            await reconciler.drain()
            print("COUNT an icon that does not arrive, three listings: \(reconciler.fullPassCount - first) passes over every conversation, its conversation read \(reads.withLock { $0 }) times, the picture asked for \(downloads.all.count { $0 == name } - asked) times")
            #expect(reconciler.fullPassCount == first && reads.withLock { $0 } == 0)
            #expect(try index.entry(id: id)?.iconData == nil, "control: it is not here yet")

            try bytes.write(to: picture, options: .atomic)
            try FileManager.default.removeItem(at: placeholder)
            scanner.push(disk())
            await reconciler.drain()
            #expect(try index.entry(id: id)?.iconData == bytes)
            #expect(reconciler.fullPassCount == first)
            await reconciler.stopAndWaitAsync()
        }
    }
#endif
