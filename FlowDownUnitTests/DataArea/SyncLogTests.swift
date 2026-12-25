@testable import ChatClientKit
import Combine
@preconcurrency @testable import FlowDown
import Foundation
import OrderedCollections
@testable import Storage
import Testing
import UIKit

/// The `[Sync]` lines: what the logs of two devices tell when they are laid side by side, and that nothing private is in them.
@Suite(.serialized, .globalAppState)
struct SyncLogTests {
    typealias F = DataAreaFixtures
    typealias Script = FDConvSessionTests.Script
    typealias Item = UbiquitousMetadataPackageScanner.MetadataItemSnapshot

    /// What the person wrote, named or received in these tests.
    private enum Private {
        static let title = "Zanzibar trip"
        static let question = "Quokka or numbat"
        static let reply = "Axolotl, clearly"
        static let error = "Pangolin limit reached"
        static let file = "Capybara photo"
        static let all = ["Zanzibar", "Quokka", "Axolotl", "Pangolin", "Capybara"]
    }

    // MARK: Two Devices

    @Test @MainActor
    func `what one device writes and another one takes has the same record, count and size in both logs`() async throws {
        let states = FileManager.default.temporaryDirectory.appendingPathComponent("sync-log-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: states, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: states) }

        // The first device writes two turns. iCloud has a state after each.
        let first = Log()
        var made = (id: "", modelID: "", attachments: [String]())
        try await SyncedDevice.with("sync-log-first") { device in
            _ = try await device.launch()
            let modelID = await Self.makeModel(on: device)
            let session = await Self.makeChat()
            try await Self.send(in: session, modelID: modelID, script: Script([.stream(Script.text(Private.reply))]), attachments: [Self.photo])
            await device.settle()
            try FileManager.default.copyItem(at: device.sandbox.container, to: states.appendingPathComponent("1"))
            try await Self.send(in: session, modelID: modelID, script: Script([.stream(Script.text(Private.reply))]))
            await device.settle()
            try FileManager.default.copyItem(at: device.sandbox.container, to: states.appendingPathComponent("2"))
            let package = try #require(session.engine).store.packageURL
            made = (session.id, modelID, ConversationConflictTests.attachments(package).map { String($0.prefix(8)) }.sorted())

            // One that fails: what the server says is not in the log.
            try await Self.send(in: session, modelID: modelID, script: Script([.status(400, #"{"error":{"message":"\#(Private.error)"}}"#)]))
            await device.settle()
        }
        let (id, modelID, attachments) = made
        try #require(!attachments.isEmpty)
        let wrote = first.sync.filter { $0.hasPrefix("wrote \(id) ") }
        try #require(wrote.count == 3, "one line for each turn")
        let last = try #require(Self.value("last", in: wrote[1]))
        #expect(last.contains("@20") && last.hasSuffix("Z"))

        // The second one has the conversation open when the second turn arrives. The photo of the first is not there.
        let second = Log()
        try await SyncedDevice.with("sync-log-second") { device in
            let container = states.appendingPathComponent("1", isDirectory: true)
            device.account.withLock { $0.container = container }
            let area = try await device.launch()
            let package = try #require(FDConvStore.existingPackage(conversationId: id, root: area.conversationsURL))
            try FileManager.default.removeItem(at: package.appendingPathComponent(ConversationFileFormat.attachmentsDirectoryName))
            let session = ConversationSessionManager.shared.session(for: id)
            await session.waitUntilOpen()
            try await second.wait { $0.hasPrefix("\(id) attachments ") }
            let missing = second.sync.first { $0.hasPrefix("\(id) attachments ") }
            #expect(missing == "\(id) attachments asked=\(attachments.count) found=0 missing=\(attachments.count) " + attachments.joined(separator: " "))
            let models = second.sync.filter { $0.hasPrefix("models total=1 added=1 changed=0 removed=0 waiting=0 unreadable=0 +\(modelID.prefix(8).lowercased())@20") }
            #expect(models.count == 1)

            let before = try ConvArea.contents(package).lines.count
            let jsonl = ConversationPackage.jsonlURL(package: package)
            let relativePath = DataAreaScan.relativePath(of: jsonl, in: container)
            let arrived = try Data(contentsOf: states.appendingPathComponent("2").appendingPathComponent(relativePath))
            try await ConvTest.runOffMain { try DataAreaFiles.writing(jsonl) { try arrived.write(to: $0) } }
            try await second.wait { $0.hasPrefix("\(id) took ") }
            await device.settle()

            let took = second.sync.filter { $0.hasPrefix("\(id) took ") }
            let after = try #require(Self.value("records", in: wrote[1]))
            #expect(took == ["\(id) took another device's change records=\(before)->\(after) changed=0 last=\(last)"])
            let bytes = try #require(Self.value("bytes", in: wrote[1]))
            #expect(bytes == "\(arrived.count)")
            let deltas = second.deltas.filter { $0.contains(" \(id.prefix(8))(bytes=\(bytes) last=20") }
            #expect(!deltas.isEmpty)
        }
        first.expectNothingPrivate()
    }

    @Test @MainActor
    func `a change that arrives while a reply runs is said to wait, once`() async throws {
        let log = Log()
        try await SyncedDevice.with("sync-log-wait") { device in
            _ = try await device.launch()
            let modelID = await Self.makeModel(on: device)
            let session = await Self.makeChat()
            let engine = try #require(session.engine)
            let script = Script([.held([Script.chunk(["role": "assistant", "content": Private.reply])], then: [Script.chunk([:], finish: "stop"), Script.done])])
            engine.httpClient = script
            defer { script.release() }
            let finished = ConvTest.Flag()
            session.doInfere(modelID: modelID, inputObject: .init(text: Private.question, options: [.tools: .bool(false)])) { finished.value = true }
            try await ConvTest.waitUntil(timeout: .seconds(30)) { session.messages.last?.document == Private.reply }

            let jsonl = ConversationPackage.jsonlURL(package: engine.store.packageURL)
            let now = ConversationTimestamp.milliseconds(of: Date())
            for number in 1 ... 2 {
                let turn = ConvArea.user(F.newId(), parent: engine.store.activeLeafId, ms: now + Int64(number), text: Private.question)
                try await ConvTest.runOffMain { try DataAreaFiles.append(turn, to: jsonl) }
                try await log.wait { $0 == "\(session.id) change from outside waits for the reply to end" }
                await device.settle()
            }
            let early = log.sync.filter { $0.hasPrefix("\(session.id) took ") }
            #expect(early.isEmpty)
            script.release()
            try await ConvTest.waitUntil(timeout: .seconds(30)) { finished.value }
            try await log.wait { $0.hasPrefix("\(session.id) took ") }
            await device.settle()
            let waits = log.sync.filter { $0.hasSuffix("waits for the reply to end") }
            #expect(waits.count == 1)
        }
        log.expectNothingPrivate()
    }

    @Test @MainActor
    func `a delete has the same time on the device it is made on and on the one that follows it`() async throws {
        let states = FileManager.default.temporaryDirectory.appendingPathComponent("sync-log-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: states, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: states) }

        let first = Log()
        var made = (id: "", other: "")
        try await SyncedDevice.with("sync-log-deletes") { device in
            _ = try await device.launch()
            made = await (Self.makeChat().id, Self.makeChat().id)
            await device.settle()
            try FileManager.default.copyItem(at: device.sandbox.container, to: states.appendingPathComponent("1"))
            ConversationManager.shared.deleteConversation(identifier: made.id)
            await device.settle()
            try FileManager.default.copyItem(at: device.sandbox.container, to: states.appendingPathComponent("2"))
        }
        let (id, other) = made
        let deleted = first.sync.first { $0.hasPrefix("deleted ") } ?? ""
        let time = try #require(Self.value("deletedAt", in: deleted))
        #expect(deleted == "deleted \(id) here deletedAt=\(time) device=\(SyncLog.device)")
        #expect(time.hasPrefix("20") && time.hasSuffix("Z"))

        let second = Log()
        try await SyncedDevice.with("sync-log-follows") { device in
            let container = states.appendingPathComponent("1", isDirectory: true)
            device.account.withLock { $0.container = container }
            let area = try await device.launch()
            try #require(ConversationManager.shared.conversationExists(id))
            let marker = ConversationDeletion.markerURL(root: area.conversationsURL, conversationId: id)
            let arrived = states.appendingPathComponent("2").appendingPathComponent(DataAreaScan.relativePath(of: marker, in: container))
            let package = try #require(FDConvStore.existingPackage(conversationId: other, root: area.conversationsURL))
            try FileManager.default.createDirectory(at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: arrived, to: marker)
            try FileManager.default.removeItem(at: package)
            await device.startAgain()
            // The first look at the disk is made on the scanner's own queue, which `settle` does not know.
            await ConversationManager.shared.files.activeReconciler?.waitForListing(timeout: 30)
            await device.settle()

            #expect(second.sync.contains("\(id) file removed, marker deletedAt=\(time)"))
            let why = second.sync.filter { $0.contains(" removed: ") || $0.contains(" removed from list: ") }
            #expect(why.contains("\(other) removed from list: package gone, marker=no deletedHere=no"))
            let marked = ["\(id) removed: marker deletedAt=\(time) deletedHere=no", "\(id) removed from list: package gone, marker=yes deletedHere=no"]
            #expect(!Set(why).isDisjoint(with: marked))
            #expect(why.count == 2, "\(why)")
        }
        first.expectNothingPrivate()
    }

    @Test @MainActor
    func `a marker that arrives while the app runs takes the row away and says whose delete it is`() async throws {
        let log = Log()
        try await SyncedDevice.with("sync-log-marker") { device in
            let area = try await device.launch()
            let id = await Self.makeChat().id
            await device.settle()
            ConversationSessionManager.shared.closeAndInvalidateAllSessions()
            await device.settle()
            let deletedAt = ConversationTimestamp.milliseconds(of: Date()) + 60000
            let marker = ConversationDeletion.markerURL(root: area.conversationsURL, conversationId: id)
            try FileManager.default.createDirectory(at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
            try ConversationDeletion.markerData(deletedAt: deletedAt).write(to: marker)
            let reconciler = try #require(ConversationManager.shared.files.activeReconciler)
            try await ConvTest.runOffMain { _ = reconciler.reconcileNow() }
            try await log.wait { $0 == "\(id) removed: marker deletedAt=\(ConversationTimestamp.string(milliseconds: deletedAt)) deletedHere=no" }
        }
        log.expectNothingPrivate()
    }

    // MARK: One Device

    @Test @MainActor
    func `the start says device, version, account and setting, and a switch and another account say what became of them`() async throws {
        try await SyncedDevice.with("sync-log-start") { device in
            let log = Log()
            _ = try await device.launch()
            DataAreaSyncStatusMonitor.shared.start()
            let version = ProcessInfo.processInfo.operatingSystemVersion
            let app = ["CFBundleShortVersionString", "CFBundleVersion"].map { Bundle.main.object(forInfoDictionaryKey: $0) as? String ?? "none" }
            #if targetEnvironment(macCatalyst)
                let system = "mac"
            #else
                let system = "ios"
            #endif
            let head = "start device=\(Storage.deviceId.prefix(8).lowercased()) app=\(app[0])(\(app[1])) os=\(system)-\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
            let account = DataAreaChooser.identity(token: DataAreaSandbox.tokenA).dropFirst("icloud-".count).prefix(8)
            #expect(log.sync.filter { $0.hasPrefix("start ") } == ["\(head) area=icloud account=\(account) sync=on container=yes token=yes"])

            let off = Log()
            _ = try await device.setSync(false)
            #expect(off.sync.first == "switch requested off")
            #expect(off.sync.contains("\(head) area=local account=local sync=off container=yes token=yes was=\(account)"))
            #expect(off.sync.contains("switch off: switched area=local waiting=0 failed=0"))
            #expect(off.sync.contains("status shown: switching") && off.sync.contains("status shown: syncOff"))

            let on = Log()
            _ = try await device.setSync(true)
            #expect(on.sync.first == "switch requested on")
            #expect(on.sync.contains("switch on: switched area=icloud waiting=0 failed=0"))

            let another = Log()
            _ = try await device.changeAccount(container: device.containerB, token: DataAreaSandbox.tokenB)
            let accountB = DataAreaChooser.identity(token: DataAreaSandbox.tokenB).dropFirst("icloud-".count).prefix(8)
            #expect(another.sync.contains("\(head) area=icloud account=\(accountB) sync=on container=yes token=yes was=\(account)"))

            let front = Log()
            let center = NotificationCenter.default
            center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
            center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
            try await front.wait { $0 == "app active" }
            center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
            await device.settle()
            center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
            await device.settle()
            #expect(front.sync.filter { $0.hasPrefix("app ") } == ["app active", "app background"])
            center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
            await device.settle()
        }
    }

    @Test
    func `a merged conflict says how many records each side had, and what became of them`() throws {
        let log = Log()
        try DataAreaSandbox.with("sync-log-conflict") { sandbox in
            let versions = FakeVersionProvider()
            let root = try ConvArea.area(sandbox, versions: versions).conversationsURL
            let id = F.newId()
            let base = try F.jsonl(id: id, entries: ["m1", "m2"])
            func adding(_ ids: [String], to file: Data) throws -> Data {
                try ids.enumerated().reduce(file) { file, next in
                    try ConversationFileWriter.appending(ConvArea.user(next.element, parent: "m2", ms: F.creationMs + 10 + Int64(next.offset), text: Private.question), to: file)
                }
            }
            // There, m2 was erased and three were added.
            let erased = ConversationFileContents.parse(base).lines.map { line in
                line.id == "m2" ? ConversationLine(json: ConversationErasure.erasedJSON(line.json, rev: F.creationMs + 15)) : line
            }
            let theirBase = try ConversationMerge.merge(contents: [.init(header: ConversationFileContents.parse(base).header, lines: erased)]).data
            let package = ConversationPackage.packageURL(root: root, conversationId: id, creationMilliseconds: F.creationMs)
            try ConversationPackage.write(jsonl: adding(["ours"], to: base), attachments: [:], to: package)
            try versions.add(ConversationConflictTests.version(sandbox, "1", jsonl: adding(["a", "b", "theirs00-last"], to: theirBase), attachments: [:]), of: package)
            #expect(try ConversationConflicts.resolve(package: package, versions: versions))

            let time = ConversationTimestamp.string(milliseconds: F.creationMs + 12)
            #expect(log.sync.filter { $0.hasPrefix("conflict ") } == [
                "conflict \(package.lastPathComponent) versions=1 here=3 others=5 onlyHere=1 onlyOthers=3 sameIdDiffers=1 "
                    + "result=6 droppedLines=0 unread=0 last=theirs00@\(time)",
            ])
        }
        // Nor the other computer's name.
        let computers = log.all.filter { $0.contains("Device B") }
        #expect(computers.isEmpty)
        log.expectNothingPrivate()
    }

    // MARK: What iCloud Lists

    @Test
    func `the states of a package are told when they change, with the reason an upload fails`() throws {
        try DataAreaSandbox.with("sync-log-listing") { sandbox in
            let root = try ConvArea.iCloudArea(sandbox, downloads: DataAreaNotes<String>()).conversationsURL
            var listing = UbiquitousPackageListing(conversationsURL: root, deletedURL: root.deletingLastPathComponent().appendingPathComponent("Deleted"))
            let package = ConversationPackage.packageURL(root: root, conversationId: F.newId(), creationMilliseconds: F.creationMs)
            let renamed = package.deletingLastPathComponent().appendingPathComponent("\(Private.file).fdconv", isDirectory: true)
            let name = package.pathComponents.suffix(3).joined(separator: "/")
            let (current, old, away) = (NSMetadataUbiquitousItemDownloadingStatusCurrent, NSMetadataUbiquitousItemDownloadingStatusDownloaded, NSMetadataUbiquitousItemDownloadingStatusNotDownloaded)
            func item(_ url: URL, _ status: String, uploaded: Bool? = true, error: (any Error)? = nil, conflict: Bool = false) -> Item {
                Item(url: url, downloadingStatus: status, uploadingError: error, isUploaded: uploaded, hasUnresolvedConflicts: conflict)
            }
            func told(_ change: () -> Void) -> [String] {
                let log = Log()
                change()
                log.expectNothingPrivate()
                return log.sync.filter { $0.hasPrefix("listing ") || $0.contains(".fdconv ") }
            }

            #expect(told { _ = listing.reset(to: [item(package, away)]) } == [
                "listing packages=1 notDownloaded=1 newerInICloud=0 waitingUpload=0 uploadUnknown=0 cannotUpload=0 conflicts=0 markers=0", "\(name) not downloaded",
            ])
            #expect(told { _ = listing.apply(added: [], changed: [item(package, away)], removed: []) }.isEmpty)
            #expect(told { _ = listing.apply(added: [], changed: [item(package, current)], removed: []) } == ["\(name) current"])
            #expect(told { _ = listing.apply(added: [], changed: [item(package, old)], removed: []) } == ["\(name) newer in iCloud"])
            #expect(told { _ = listing.apply(added: [], changed: [item(package, current, uploaded: false)], removed: []) } == ["\(name) current", "\(name) waiting to upload"])
            let full = NSError(domain: NSCocoaErrorDomain, code: NSUbiquitousFileNotUploadedDueToQuotaError, userInfo: [NSLocalizedDescriptionKey: Private.error])
            #expect(told { _ = listing.apply(added: [], changed: [item(package, current, uploaded: false, error: full)], removed: []) } == ["\(name) cannot upload: NSCocoaErrorDomain 4354"])
            #expect(told { _ = listing.apply(added: [], changed: [item(package, current)], removed: []) } == ["\(name) uploaded"])
            // "uploaded" is only said when iCloud says it. That it gives no value is said once.
            let steps: [(uploaded: Bool?, said: [String])] = [
                (false, ["\(name) waiting to upload"]), (nil, ["\(name) upload state unknown"]), (false, ["\(name) waiting to upload"]),
                (nil, []), (true, ["\(name) uploaded"]), (nil, []),
            ]
            for step in steps {
                let lines = told { _ = listing.apply(added: [], changed: [item(package, current, uploaded: step.uploaded)], removed: []) }
                #expect(lines == step.said)
            }
            #expect(told { _ = listing.apply(added: [], changed: [item(package, current, conflict: true)], removed: []) } == ["\(name) conflict"])
            // What changed between two whole listings is told too.
            let next = told { _ = listing.reset(to: [item(package, current), item(renamed, away)]) }
            #expect(next.first == "listing packages=2 notDownloaded=1 newerInICloud=0 waitingUpload=0 uploadUnknown=0 cannotUpload=0 conflicts=0 markers=0")
            #expect(next.count == 3 && next.contains("\(name) current"))
            let named = next.filter { $0.contains("/named-") && $0.hasSuffix(".fdconv not downloaded") }
            #expect(named.count == 1, "\(next)")
            #expect(told { _ = listing.reset(to: [item(package, current), item(renamed, away)]) }.isEmpty)
        }
    }

    @Test
    func `a delete from another device is told when its marker arrives, however iCloud lists it`() throws {
        try DataAreaSandbox.with("sync-log-markers") { sandbox in
            let area = try ConvArea.iCloudArea(sandbox, downloads: DataAreaNotes<String>())
            var listing = UbiquitousPackageListing(conversationsURL: area.conversationsURL, deletedURL: area.deletedURL)
            let ids = (0 ..< 3).map { _ in F.newId() }
            let markers = ids.map {
                Item(url: area.deletedURL.appendingPathComponent($0), downloadingStatus: NSMetadataUbiquitousItemDownloadingStatusCurrent, isUploaded: true)
            }
            let log = Log()
            _ = listing.reset(to: [markers[0]])
            let early = log.sync.filter { $0.hasSuffix(" marker arrived") }
            #expect(early.isEmpty, "it was here before")
            _ = listing.apply(added: [markers[1]], changed: [], removed: [])
            _ = listing.apply(added: [], changed: [markers[1]], removed: [])
            _ = listing.reset(to: markers)
            let arrived = log.sync.filter { $0.hasSuffix(" marker arrived") }
            #expect(arrived == ["\(ids[1]) marker arrived", "\(ids[2]) marker arrived"])
        }
    }

    /// Two states for each of 3000 would be 6000 lines. Of a few at a time, 100 in ten minutes are named, then every 100th is
    /// counted.
    @Test
    func `the first listing of 3000 conversations, downloaded a few at a time, writes fewer than 150 lines`() throws {
        try DataAreaSandbox.with("sync-log-first") { sandbox in
            let root = try ConvArea.iCloudArea(sandbox, downloads: DataAreaNotes<String>()).conversationsURL
            var listing = UbiquitousPackageListing(conversationsURL: root, deletedURL: root.deletingLastPathComponent().appendingPathComponent("Deleted"))
            let packages = (0 ..< 3000).map {
                ConversationPackage.packageURL(root: root, conversationId: F.newId(), creationMilliseconds: F.creationMs + Int64($0) * 3_600_000)
            }
            let log = Log()
            _ = listing.reset(to: packages.map { Item(url: $0, downloadingStatus: NSMetadataUbiquitousItemDownloadingStatusNotDownloaded) })
            #expect(log.sync.filter { $0.hasPrefix("listing ") } == ["listing packages=3000 notDownloaded=3000 newerInICloud=0 waitingUpload=0 uploadUnknown=3000 cannotUpload=0 conflicts=0 markers=0"])
            for start in stride(from: 0, to: 3000, by: 3) {
                let arrived = packages[start ..< start + 3].map { Item(url: $0, downloadingStatus: NSMetadataUbiquitousItemDownloadingStatusCurrent) }
                _ = listing.apply(added: [], changed: arrived, removed: [])
            }
            let lines = log.sync.filter { $0.hasPrefix("listing ") || $0.hasPrefix("many ") || $0.contains(".fdconv ") }
            #expect(lines.count > 100 && lines.count < 150, "\(lines.count)")
            #expect(lines.last == "listing packages=3000 notDownloaded=0 newerInICloud=0 waitingUpload=0 uploadUnknown=3000 cannotUpload=0 conflicts=0 markers=0")

            // Ten minutes later a single one is named again.
            listing.log.now = { Date().addingTimeInterval(600) }
            let later = Log()
            _ = listing.apply(added: [], changed: [Item(url: packages[0], downloadingStatus: NSMetadataUbiquitousItemDownloadingStatusCurrent, isUploaded: false)], removed: [])
            let named = later.sync.filter { $0.hasSuffix("\(packages[0].lastPathComponent) waiting to upload") }
            #expect(named.count == 1)
        }
    }

    @Test @MainActor
    func `a device that starts with 3000 conversations in iCloud writes fewer than 20 lines`() async throws {
        let log = Log()
        try await SyncedDevice.with("sync-log-many") { device in
            let root = device.sandbox.container.appendingPathComponent("FlowDown/Conversations", isDirectory: true)
            try await ConvTest.runOffMain {
                for number in 0 ..< 3000 { try F.package(id: F.newId(), entries: ["m1"], root: root, creationMs: F.creationMs + Int64(number) * 60000) }
            }
            _ = try await device.launch()
            try await ConvTest.waitUntil(timeout: .seconds(60)) { ConversationManager.shared.conversations.value.count == 3000 }
            await device.settle()
            #expect(log.sync.count < 20, "\(log.sync)")
        }
    }

    // MARK: Models, Tool Servers, Templates

    @Test @MainActor
    func `models are told when they changed, by id and time, and only counted when they are many`() async throws {
        // The test host has read its own.
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        await SmallFilesCoordinator.shared.waitForPendingWrites()
        await DataAreaQueue.drainAllQueues()
        func model(_ id: String, _ time: Int64) -> CloudModelFile {
            CloudModelFile(cloudModel: CloudModel(deviceId: "", objectId: id, model_identifier: Private.title), modifiedMs: time * 1000)
        }
        let ids = (0 ..< 12).map { _ in F.newId() }.sorted()
        let syncLog = SmallFileSyncLog()
        func told(_ items: [CloudModelFile], waiting: [String] = []) -> [String] {
            let log = Log()
            syncLog.note(SmallFileLoadResult(items: items, downloadingFiles: waiting), areaRootPath: "/a")
            log.expectNothingPrivate()
            return log.sync.filter { $0.hasPrefix("models ") }
        }
        func name(_ index: Int, _ time: String) -> String { "\(ids[index].prefix(8))@1970-01-01T00:00:\(time).000Z" }
        #expect(told([model(ids[0], 10)]) == ["models total=1 added=1 changed=0 removed=0 waiting=0 unreadable=0 +\(name(0, "10"))"])
        #expect(told([model(ids[0], 10)]).isEmpty)
        #expect(told([model(ids[0], 11), model(ids[1], 12)], waiting: ["x"]) == [
            "models total=2 added=1 changed=1 removed=0 waiting=1 unreadable=0 +\(name(1, "12")) ~\(name(0, "11"))",
        ])
        #expect(told([model(ids[1], 12)]) == ["models total=1 added=0 changed=0 removed=1 waiting=0 unreadable=0 -\(name(0, "11"))"])
        #expect(told(ids.map { model($0, 12) }) == ["models total=12 added=11 changed=0 removed=0 waiting=0 unreadable=0"])
    }

    // MARK: Names and Errors

    /// The lines that are not `[Sync]` too. A downloaded one of the two is open, the other one waits for iCloud.
    @Test @MainActor
    func `no line tells the name a person gave to a conversation's file or folder, nor what a reply says`() async throws {
        let log = Log()
        try await SyncedDevice.with("sync-log-names") { device in
            let area = try await device.launch()
            let session = await Self.makeChat()
            await device.settle()
            let package = try #require(FDConvStore.existingPackage(conversationId: session.id, root: area.conversationsURL))
            let folder = package.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(Private.title, isDirectory: true)
            let named = folder.appendingPathComponent("\(Private.file).fdconv", isDirectory: true)
            try await ConvTest.runOffMain {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try FileManager.default.moveItem(at: package, to: named)
                try FileManager.default.copyItem(at: named, to: folder.appendingPathComponent("\(Private.file) 2.fdconv", isDirectory: true))
                // A row that waits has its path as its id. Small letters are the same in both, so a line with the id is found too.
                let away = folder.deletingLastPathComponent().appendingPathComponent(Private.file.lowercased(), isDirectory: true)
                try F.placeholder(for: away.appendingPathComponent("\(Private.error.lowercased()).fdconv", isDirectory: true))
            }
            let reconciler = try #require(ConversationManager.shared.files.activeReconciler)
            try await ConvTest.runOffMain { _ = reconciler.reconcileNow() }
            ConvTest.append(session, .assistant, Private.reply)
            session.save()
            await device.settle()
            let waiting = try #require(ConversationManager.shared.conversations.value.keys.first { $0.hasPrefix(ConversationIndex.placeholderIdPrefix) })
            await ConversationSessionManager.shared.session(for: waiting).waitUntilOpen()
            await device.startAgain()
            await ConversationSessionManager.shared.session(for: session.id).waitUntilOpen()
            #expect(ConversationSession.resolveReferences(in: "\(Private.reply) [^Quokka1].", with: [:]) == "\(Private.reply).")

            // Each of them was said.
            for part in [" moved from ", "two packages of conversation ", "is not downloaded yet", "cannot request opened conversation ", "removing unresolved reference"] {
                try await ConvTest.waitUntil(timeout: .seconds(20), pollInterval: .milliseconds(100)) { log.all.contains { $0.contains(part) } }
            }
        }
        log.expectNothingPrivate()
    }

    @Test
    func `an error is its domain and code, and what a person named is a hash that is the same everywhere`() {
        let room = NSError(domain: NSPOSIXErrorDomain, code: 28)
        let error = NSError(domain: NSCocoaErrorDomain, code: 640, userInfo: [NSFilePathErrorKey: "/\(Private.title).txt", NSUnderlyingErrorKey: room])
        #expect(error.logCode == "NSCocoaErrorDomain 640 (NSPOSIXErrorDomain 28)")

        let given = "2025-12/2025-12-15/08-04-27-0a1b2c3d.fdconv"
        #expect(SyncLog.package(given) == given)
        let named = SyncLog.package("2025-12/\(Private.title)/Caf\u{E9}.fdconv")
        #expect(named == SyncLog.package("2025-12/\(Private.title)/Cafe\u{301}.fdconv"))
        #expect(named.wholeMatch(of: #/2025-12/named-[0-9a-f]{8}/named-[0-9a-f]{8}\.fdconv/#) != nil, "\(named)")
        #expect(SyncLog.time(.max) == "none")
    }

    @Test
    func `an id without a conversation is its file, and a file is only told by a name the app gave`() {
        let id = "0A1B2C3D-1111-4111-8111-111111111111"
        #expect(SyncLog.id(id) == id)
        let waiting = SyncLog.id("fdconv-pending:2025-12/2025-12-15/\(Private.file).fdconv")
        #expect(waiting.wholeMatch(of: #/2025-12/2025-12-15/named-[0-9a-f]{8}\.fdconv/#) != nil, "\(waiting)")

        let hash = String(repeating: "a1", count: 32)
        for own in ["Models/\(id).fdmodel", "Conversations/2025-12/2025-12-15/08-04-27-0a1b2c3d.fdconv/conversation.jsonl", "\(hash).png", "Deleted/\(id)"] {
            #expect(SyncLog.file(own) == own)
        }
        let model = SyncLog.file("Models/\(Private.title).fdmodel")
        #expect(model.wholeMatch(of: #/Models/named-[0-9a-f]{8}\.fdmodel/#) != nil, "\(model)")
        let picture = SyncLog.file("\(Private.title)/\(Private.file).png")
        #expect(picture.wholeMatch(of: #/named-[0-9a-f]{8}/named-[0-9a-f]{8}/#) != nil, "\(picture)")
    }

    // MARK: Share

    @Test
    func `a shared log goes on across the files that rotated away, from the start of a line`() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = LogStore(directory: folder, maxFileSize: 1000, maxFiles: 5)
        for number in 100 ..< 160 { store.append(level: .info, category: "App", message: "line \(number)") }
        store.flush()
        let limit = 2500
        let shared = store.readRecent(maxBytes: limit)
        #expect(shared.count <= limit && shared.count > limit - 60)
        let lines = String(decoding: shared, as: UTF8.self).split(separator: "\n")
        #expect(lines.allSatisfy { $0.hasPrefix("20") })
        let numbers = lines.compactMap { Int($0.suffix(3)) }
        #expect(numbers == Array(160 - lines.count ..< 160))
        #expect(String(decoding: store.readRecent(), as: UTF8.self).split(separator: "\n").count == 60)
        #expect(store.readTail(maxBytes: limit).utf8.count < 1000, "the viewer reads what is written now only")
    }

    // MARK: The Log

    /// What the app logs from now on.
    struct Log {
        private let mark = "test \(UUID().uuidString)"

        init() { Logger.app.infoFile(mark) }

        var all: [String] {
            LogStore.shared.flush()
            let lines = String(decoding: LogStore.shared.readRecent(), as: UTF8.self).components(separatedBy: "\n")
            return Array(lines.drop { !$0.hasSuffix(mark) }.dropFirst())
        }

        var sync: [String] { texts(after: "[Sync] ") }
        var deltas: [String] { texts(after: "[Index] delta: ") }

        private func texts(after prefix: String) -> [String] {
            all.compactMap { line in line.range(of: "] \(prefix)").map { String(line[$0.upperBound...]) } }
        }

        @MainActor
        func wait(for isIt: (String) -> Bool) async throws {
            try await ConvTest.waitUntil(timeout: .seconds(20), pollInterval: .milliseconds(100)) { sync.contains(where: isIt) }
        }

        /// In no line of the whole log.
        func expectNothingPrivate(sourceLocation: SourceLocation = #_sourceLocation) {
            let found = all.filter { line in Private.all.contains { line.localizedCaseInsensitiveContains($0) } }
            #expect(found.isEmpty, "\(found.prefix(5))", sourceLocation: sourceLocation)
        }
    }

    private static func value(_ name: String, in line: String) -> String? {
        line.split(separator: " ").first { $0.hasPrefix("\(name)=") }.map { String($0.dropFirst(name.count + 1)) }
    }

    // MARK: A Conversation

    private static var photo: RichEditorView.Object.Attachment {
        let data = ModelManager.testImage.pngData() ?? Data()
        return .init(
            type: .image, name: "\(Private.file).png", previewImage: data, imageRepresentation: data, textRepresentation: Private.file,
            storageSuffix: UUID().uuidString,
        )
    }

    @MainActor
    private static func makeModel(on device: SyncedDevice) async -> ModelManager.ModelIdentifier {
        let model = CloudModel(
            deviceId: Storage.deviceId, model_identifier: "gpt-4.1", endpoint: KWWKParity.endpoint, token: KWWKParity.token, context: .medium_64k,
            capabilities: [.tool, .visual], response_format: .chatCompletions,
        )
        ModelManager.shared.insertCloudModel(model)
        await SmallFilesCoordinator.shared.waitForPendingWrites()
        await device.settle()
        return model.id
    }

    @MainActor
    private static func makeChat() async -> ConversationSession {
        let id = ConversationManager.shared.createNewConversation {
            $0.update(\.title, to: Private.title)
            $0.update(\.shouldAutoRename, to: false)
        }.id
        let session = ConversationSessionManager.shared.session(for: id)
        await session.waitUntilOpen()
        for (role, text) in [(Message.Role.user, Private.question), (.assistant, Private.reply)] {
            ConvTest.append(session, role, text)
            session.save()
            session.notifyMessagesDidChange()
        }
        return session
    }

    @MainActor
    private static func send(
        in session: ConversationSession, modelID: ModelManager.ModelIdentifier, script: Script, attachments: [RichEditorView.Object.Attachment] = [],
    ) async throws {
        session.engine?.httpClient = script
        let finished = ConvTest.Flag()
        let object = RichEditorView.Object(text: Private.question, attachments: attachments, options: [.tools: .bool(false)])
        session.doInfere(modelID: modelID, inputObject: object) { finished.value = true }
        try await ConvTest.waitUntil(timeout: .seconds(30)) { finished.value }
    }
}
