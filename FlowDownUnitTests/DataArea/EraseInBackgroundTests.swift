import Combine
@preconcurrency @testable import FlowDown
import Foundation
import OrderedCollections
import os
@testable import Storage
import Testing

/// "Erase All Data" goes on while the app is used, and at the next launch when the app is closed: what is made or written
/// since the person asked for it stays, everything else goes.
@Suite(.serialized, .globalAppState)
struct EraseInBackgroundTests {
    typealias F = DataAreaFixtures

    // MARK: While the App Is Used

    @Test(arguments: [true, false]) @MainActor
    func `a model, its key, a chat and a draft made while 300 chats are erased are there afterwards`(isSynced: Bool) async throws {
        try await Self.withChats(300, "meanwhile", isSynced: isSynced) { device, area, old in
            let hold = Hold(at: old, after: 3)
            defer { hold.end() }
            let erase = Task { try await DataMaintenance.eraseAllData() }
            try await hold.reached()
            #expect(device.titlesInApp.isEmpty, "the old chats are gone at once")
            #expect(ModelManager.shared.cloudModels.value.isEmpty)
            #expect(!DataAreaSwitchCoordinator.shared.isReplacingArea && !DataAreaSwitchCoordinator.shared.mayFillList)

            let made = try await Made(on: device, in: area)
            hold.end()
            try await erase.value
            await device.settle()
            await made.expectIsThere(on: device, in: area)
            #expect(DataEraser.shared.progress.value == .init(step: .finished, erased: old.count, total: old.count, isSynced: isSynced))
            #expect(!F.exists(EraseRecordStore.fileURL(for: area)))

            // Not only in the list.
            await device.startAgain()
            await made.expectIsThere(on: device, in: area)
        }
    }

    @Test @MainActor
    func `with sync on the count goes up with every single chat, from the first one`() async throws {
        try await Self.withChats(12, "count", isSynced: true) { _, _, old in
            let seen = OSAllocatedUnfairLock<[String: Set<Int>]>(initialState: [:])
            DataAreaFiles.accessProbe = { url in
                guard let id = old.id(at: url), let progress = DataEraser.shared.latest, progress.step == .conversations else { return }
                _ = seen.withLock { $0[id, default: []].insert(progress.erased) }
            }
            defer { DataAreaFiles.accessProbe = nil }
            try await DataMaintenance.eraseAllData()
            DataAreaFiles.accessProbe = nil
            let counts = seen.withLock { $0 }
            #expect(counts.count == old.count)
            #expect(counts.values.allSatisfy { $0.count == 1 }, "a chat is marked and removed in one step: \(counts.values.map { $0.sorted() })")
            #expect(Set(counts.values.flatMap { $0 }) == Set(0 ..< old.count))
        }
    }

    @Test @MainActor
    func `what another device writes to a chat that is about to be erased keeps it`() async throws {
        try await Self.withChats(6, "went-on", isSynced: true) { device, area, old in
            let hold = Hold(at: old, after: 1)
            defer { hold.end() }
            let erase = Task { try await DataMaintenance.eraseAllData() }
            try await hold.reached()
            // They go in the order of their dates.
            let (last, package) = try #require(old.packages.max { $0.value.path < $1.value.path })
            let later = Date().addingTimeInterval(60)
            let entry = F.entry("Written elsewhere", ms: ConversationTimestamp.milliseconds(of: later))
            let jsonl = ConversationPackage.jsonlURL(package: package)
            try ConversationFileWriter.appending(entry, to: Data(contentsOf: jsonl)).write(to: jsonl)
            try FileManager.default.setAttributes([.modificationDate: later], ofItemAtPath: jsonl.path)
            hold.end()
            try await erase.value
            await device.settle()
            #expect(device.conversationIds(in: area) == [last])
            #expect(DataEraser.shared.progress.value == .init(step: .finished, erased: 5, total: 5, isSynced: true))
            #expect(ConversationManager.shared.conversation(identifier: last) != nil)
            #expect(ConversationDeletion.marker(at: ConversationDeletion.markerURL(root: area.conversationsURL, conversationId: last)) == nil)
        }
    }

    // MARK: Closed Before the End

    @Test(arguments: [true, false]) @MainActor
    func `closed halfway, the next launch erases the rest and nothing that is new`(isSynced: Bool) async throws {
        try await Self.withChats(40, "closed", isSynced: isSynced) { device, area, old in
            let hold = Hold(at: old, after: 20)
            defer { hold.end() }
            let erase = Task { try await DataMaintenance.eraseAllData() }
            try await hold.reached()
            let made = try await Made(on: device, in: area)
            let disk = try Disk(of: device)
            // Not by their ids: the package it stopped at cannot be read.
            #expect(FDConvStore.packages(root: area.conversationsURL).count == old.count - 20 + 1)
            hold.end()
            try await erase.value

            await device.startAgain { disk.putBack() }
            try disk.check()
            let opened = try #require(FDConvDataArea.activeArea)
            try #require(opened.kind == area.kind)
            await made.expectIsThere(on: device, in: opened)
            #expect(DataEraser.shared.latest?.step == .finished)
            #expect(!F.exists(EraseRecordStore.fileURL(for: opened)))

            // Nothing comes back from the old database either.
            await device.startAgain()
            await made.expectIsThere(on: device, in: opened)
            let other = try await device.setSync(!isSynced)
            await made.expectIsThere(on: device, in: other)
        }
    }

    @Test @MainActor
    func `closed while the models are erased, the next launch erases them and the chats`() async throws {
        try await Self.withChats(5, "closed-models", isSynced: true) { device, area, old in
            let models = area.modelsURL.path
            let hold = Hold { $0.path.hasPrefix(models) && DataEraser.shared.latest?.step == .models }
            defer { hold.end() }
            let erase = Task { try await DataMaintenance.eraseAllData() }
            try await hold.reached()
            let disk = try Disk(of: device)
            hold.end()
            try await erase.value

            await device.startAgain { disk.putBack() }
            try disk.check()
            let opened = try #require(FDConvDataArea.activeArea)
            #expect(old.left(in: opened).isEmpty && device.modelFiles(in: opened).isEmpty)
            #expect(Set(device.titlesInApp).isDisjoint(with: OldAppData.chatTitles))
            #expect(ModelManager.shared.cloudModels.value.isEmpty && MCPService.shared.servers.value.isEmpty)
        }
    }

    @Test @MainActor
    func `what was left to erase in one iCloud waits until its account is back, and goes nowhere else`() async throws {
        try await Self.withChats(8, "account", isSynced: true) { device, area, old in
            let hold = Hold(at: old, after: 4)
            defer { hold.end() }
            let erase = Task { try await DataMaintenance.eraseAllData() }
            try await hold.reached()
            let disk = try Disk(of: device)
            hold.end()
            try await erase.value

            let accountA = device.account.withLock { $0 }
            await device.startAgain {
                disk.putBack()
                device.account.withLock { $0 = .init(container: device.containerB, token: DataAreaSandbox.tokenB) }
            }
            try disk.check()
            let other = try #require(FDConvDataArea.activeArea)
            try #require(other.kind == .iCloud && other.identity != area.identity)
            let theirs = try F.package(id: F.newId(), entries: ["Theirs"], root: other.conversationsURL)
            await device.startAgain()
            #expect(F.exists(theirs))
            #expect(Self.packages(at: accountA.container).count == 4)

            let back = try await device.changeAccount(container: accountA.container, token: accountA.token)
            #expect(old.left(in: back).isEmpty)
            #expect(F.exists(theirs))
        }
    }

    enum Changed: CaseIterable, Sendable { case beforeAnythingIsErased, beforeTheKeys }

    @Test(arguments: Changed.allCases) @MainActor
    func `the keys of an account that signs in before the models are erased stay`(_ changed: Changed) async throws {
        try await Self.withChats(4, "account-keys-\(changed)", isSynced: true) { device, area, old in
            let accountA = device.account.withLock { $0 }
            let theirs = ModelSecret(token: "their-key")
            @MainActor func signIn() throws {
                device.account.withLock { $0 = .init(container: device.containerB, token: DataAreaSandbox.tokenB) }
                try device.secretStore.writeModelSecret(theirs, for: "their-model")
            }
            if changed == .beforeAnythingIsErased {
                try signIn()
                await #expect(throws: (any Error).self) { try await DataMaintenance.eraseAllData() }
                #expect(old.left(in: area).count == old.count && !device.modelFiles(in: area).isEmpty)
            } else {
                let models = area.modelsURL.path
                let hold = Hold { $0.path.hasPrefix(models) && DataEraser.shared.latest?.step == .models }
                defer { hold.end() }
                let erase = Task { try await DataMaintenance.eraseAllData() }
                try await hold.reached()
                try signIn()
                hold.end()
                await #expect(throws: (any Error).self) { try await erase.value }
            }
            #expect(device.secretStore.readModelSecret(for: "their-model") == theirs)
            #expect(!DataEraser.shared.isRunning)

            let other = try await device.changeAccount(container: device.containerB, token: DataAreaSandbox.tokenB)
            try #require(other.kind == .iCloud && other.identity != area.identity)
            #expect(DataEraser.shared.latest == nil, "nothing to try again there")
            let back = try await device.changeAccount(container: accountA.container, token: accountA.token)
            // What was begun goes on.
            #expect(old.left(in: back).count == (changed == .beforeTheKeys ? 0 : old.count))
            #expect(device.modelFiles(in: back).isEmpty == (changed == .beforeTheKeys))
            #expect(device.secretStore.readModelSecret(for: "their-model") == theirs)
        }
    }

    enum Away: CaseIterable, Sendable { case whileModelsAreErased, whileChatsAreErased }

    @Test(arguments: Away.allCases) @MainActor
    func `when the account is away for a moment the erase goes on once it is back, without a new start`(_ away: Away) async throws {
        try await Self.withChats(8, "moment-\(away)", isSynced: true) { device, area, old in
            let models = area.modelsURL.path
            let hold = away == .whileChatsAreErased ? Hold(at: old, after: 3)
                : Hold { $0.path.hasPrefix(models) && DataEraser.shared.latest?.step == .models }
            defer { hold.end() }
            let erase = Task { try await DataMaintenance.eraseAllData() }
            try await hold.reached()
            let accountA = device.account.withLock { now in
                defer { now = .init(container: nil, token: nil) }
                return now
            }
            hold.end()
            await #expect(throws: (any Error).self) { try await erase.value }
            #expect(!old.left(in: area).isEmpty)

            let back = try await device.changeAccount(container: accountA.container, token: accountA.token)
            #expect(back === area, "the same data area is still in use")
            #expect(old.left(in: back).isEmpty && device.modelFiles(in: back).isEmpty)
            #expect(DataEraser.shared.latest?.step == .finished)
            #expect(!F.exists(EraseRecordStore.fileURL(for: back)))
        }
    }

    @Test @MainActor
    func `while the list of what is left cannot be read nothing is erased`() async throws {
        try await Self.withChats(6, "unreadable", isSynced: false) { device, _, old in
            let hold = Hold(at: old, after: 2)
            defer { hold.end() }
            let erase = Task { try await DataMaintenance.eraseAllData() }
            try await hold.reached()
            let disk = try Disk(of: device)
            hold.end()
            try await erase.value

            let list = try EraseRecordStore.fileURL(for: #require(FDConvDataArea.activeArea))
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: list.path) }
            await device.startAgain {
                disk.putBack()
                try? FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: list.path)
            }
            try disk.check()
            let opened = try #require(FDConvDataArea.activeArea)
            #expect(old.left(in: opened).count == 4)

            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: list.path)
            await device.startAgain()
            #expect(old.left(in: opened).isEmpty)
        }
    }

    // MARK: Not Everything Could Be Erased

    @Test(arguments: [true, false]) @MainActor
    func `chats that cannot be erased come back, and trying again erases only those`(isSynced: Bool) async throws {
        try await Self.withChats(10, "failed", isSynced: isSynced) { device, area, old in
            let locked = Dictionary(uniqueKeysWithValues: old.packages.sorted { $0.key < $1.key }.prefix(3).map { ($0.key, $0.value) })
            defer { Self.setLocked(false, locked) }
            Self.setLocked(true, locked)
            await #expect(throws: (any Error).self) { try await DataMaintenance.eraseAllData() }
            await device.settle()
            #expect(DataEraser.shared.progress.value?.step == .failed(left: 3))
            #expect(device.conversationIds(in: area) == locked.keys.sorted())
            #expect(Set(ConversationManager.shared.conversations.value.keys) == Set(locked.keys))
            #expect(locked.keys.allSatisfy {
                ConversationDeletion.marker(at: ConversationDeletion.markerURL(root: area.conversationsURL, conversationId: $0)) == nil
            })

            let made = try await Made(on: device, in: area)
            await device.settle()
            Self.setLocked(false, locked)
            try await DataEraser.shared.retry()
            await device.settle()
            #expect(DataEraser.shared.progress.value == .init(step: .finished, erased: 3, total: 3, isSynced: isSynced))
            await made.expectIsThere(on: device, in: area)
        }
    }

    @Test @MainActor
    func `when the models cannot be erased, trying again erases everything that was there and nothing newer`() async throws {
        try await Self.withChats(4, "failed-models", isSynced: true) { device, area, old in
            let markers = area.deletedURL
            try FileManager.default.createDirectory(at: markers, withIntermediateDirectories: true)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: markers.path) }
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: markers.path)
            await #expect(throws: (any Error).self) { try await DataMaintenance.eraseAllData() }
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: markers.path)
            await device.settle()
            #expect(DataEraser.shared.progress.value?.step == .failed(left: nil))
            #expect(device.conversationIds(in: area).count == old.count)

            let made = try await Made(on: device, in: area)
            await device.settle()
            try await DataEraser.shared.retry()
            await device.settle()
            #expect(DataEraser.shared.progress.value?.step == .finished)
            await made.expectIsThere(on: device, in: area)
        }
    }

    @Test @MainActor
    func `trying again after the models could not be erased leaves evaluations, downloads and shared models made since`() async throws {
        try await Self.withChats(3, "failed-made-since", isSynced: true) { device, area, _ in
            let markers = area.deletedURL
            try FileManager.default.createDirectory(at: markers, withIntermediateDirectories: true)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: markers.path) }
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: markers.path)
            await #expect(throws: (any Error).self) { try await DataMaintenance.eraseAllData() }
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: markers.path)
            await device.settle()
            #expect(DataEraser.shared.progress.value?.step == .failed(left: nil))

            let evaluationsFolder = device.sandbox.folder.appendingPathComponent("Evaluations", isDirectory: true)
            DataMaintenance.evaluationDeleteHandler = { try EvaluationSessionManager(directory: evaluationsFolder).deleteAll(notNewerThan: $0) }
            let downloads = DataMaintenance.localModelDownloadTempDirProvider()
            let shared = try #require(DataMaintenance.appGroupCloudModelsURL())
            let there = Date(timeIntervalSinceNow: -3600), since = Date(timeIntervalSinceNow: 1)
            func make(_ path: String, in folder: URL, at date: Date) throws -> URL {
                let file = folder.appendingPathComponent(path), parent = file.deletingLastPathComponent()
                try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
                try Data("x".utf8).write(to: file)
                for url in parent == folder ? [file] : [parent, file] {
                    try FileManager.default.setAttributes([.creationDate: date, .modificationDate: date], ofItemAtPath: url.path)
                }
                return file
            }
            let old = try [
                make("session-\(UUID().uuidString).json", in: evaluationsFolder, at: there),
                make("stopped/download.json", in: downloads, at: there),
                make("gone.plist", in: shared, at: there),
                // Its list is written again whenever a model changes, with what could not be erased.
                make("\(OldAppData.modelId).plist", in: shared, at: since),
            ]
            let new = try [
                make("session-\(UUID().uuidString).json", in: evaluationsFolder, at: since),
                make("started/download.json", in: downloads, at: since),
                make("made.plist", in: shared, at: since),
            ]
            // A download that was there and went on since.
            let wentOn = try make("went-on/download.json", in: downloads, at: since)
            try FileManager.default.setAttributes(
                [.creationDate: there, .modificationDate: there], ofItemAtPath: wentOn.deletingLastPathComponent().path,
            )

            try await DataEraser.shared.retry()
            #expect(DataEraser.shared.progress.value?.step == .finished)
            #expect(old.filter(F.exists).map(\.lastPathComponent) == [], "there before")
            #expect((new + [wentOn]).filter { !F.exists($0) }.map(\.path) == [], "made since")
        }
    }

    @Test @MainActor
    func `trying again begins anew when the data could not even be opened`() async throws {
        try await Self.withChats(3, "not-opened", isSynced: false) { _, _, old in
            let directories = FDConvDataArea.directoriesProvider
            defer { FDConvDataArea.directoriesProvider = directories }
            FDConvDataArea.clearActiveArea()
            FDConvDataArea.directoriesProvider = { throw CocoaError(.fileReadUnknown) }
            await #expect(throws: (any Error).self) { try await DataMaintenance.eraseAllData() }
            #expect(DataEraser.shared.latest?.step == .failed(left: nil))
            await #expect(throws: (any Error).self, "still not") { try await DataEraser.shared.retry() }
            #expect(DataEraser.shared.latest?.step == .failed(left: nil))

            FDConvDataArea.directoriesProvider = directories
            try await DataEraser.shared.retry()
            #expect(DataEraser.shared.latest?.step == .finished)
            #expect(try old.left(in: #require(FDConvDataArea.activeArea)).isEmpty)
            // Tapped once more: nothing is left to try.
            try await DataEraser.shared.retry()
            #expect(DataEraser.shared.latest?.step == .finished)
        }
    }

    // MARK: The List

    @Test @MainActor
    func `a chat that is not downloaded has the id it has in the list, also in a folder with capitals`() async throws {
        try await Self.withChats(3, "capitals", isSynced: true) { device, area, old in
            _ = try F.placeholder(for: area.conversationsURL.appendingPathComponent("Recipes/Bread/Loaf.fdconv", isDirectory: true))
            await device.startAgain()
            let id = try #require(ConversationManager.shared.conversations.value.keys.first { old.packages[$0] == nil })
            #expect(id == ConversationIndex.placeholderId(forPackagePath: "Recipes/Bread/Loaf.fdconv").lowercased())
            let record = EraseRecord.everything(in: area, token: nil, erasedAt: 1, listed: [], alsoSmallFiles: [], localModels: [])
            #expect(record.deletionTimes[id] == 1, "hidden at once at the next launch")

            ConversationManager.shared.setRichEditorObject(identifier: id, .init(text: "Not sent yet"))
            let markers = area.deletedURL
            try FileManager.default.createDirectory(at: markers, withIntermediateDirectories: true)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: markers.path) }
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: markers.path)
            await #expect(throws: (any Error).self) { try await DataMaintenance.eraseAllData() }
            await device.settle()
            #expect(ConversationManager.shared.conversations.value[id] != nil, "nothing was erased")
            #expect(ConversationManager.shared.getRichEditorObject(identifier: id)?.text == "Not sent yet")
        }
    }

    @Test
    func `a list that cannot be decoded is moved aside, and one of this device stays when iCloud is opened`() throws {
        let sandbox = try DataAreaSandbox("erase-list")
        defer { sandbox.finish() }
        let local = try sandbox.setup(sandbox.environment(iCloud: false, syncEnabled: false)).area
        let iCloud = try sandbox.setup(sandbox.environment(iCloud: true, syncEnabled: true)).area
        func record(_ area: any DataArea, _ token: Data?) -> EraseRecord {
            EraseRecord(areaIdentity: area.identity, accountToken: token, erasedAt: 1, conversations: [.init(id: "a", package: nil)], rest: nil)
        }
        let url = EraseRecordStore.fileURL(for: local)
        try #require(url == EraseRecordStore.fileURL(for: iCloud))
        try EraseRecordStore.save(record(local, nil), for: local)
        try EraseRecordStore.save(record(iCloud, DataAreaSandbox.tokenA), for: iCloud)
        #expect(try EraseRecordStore.record(for: local, token: nil) == record(local, nil))
        #expect(try EraseRecordStore.record(for: iCloud, token: DataAreaSandbox.tokenA) == record(iCloud, DataAreaSandbox.tokenA))
        try EraseRecordStore.remove(for: iCloud, token: DataAreaSandbox.tokenA)
        #expect(try EraseRecordStore.record(for: local, token: nil) == record(local, nil), "until it is erased, too")
        try EraseRecordStore.remove(for: local, token: nil)
        #expect(!F.exists(url))

        try Data("not a list".utf8).write(to: url)
        #expect(try EraseRecordStore.record(for: iCloud, token: nil) == nil)
        #expect(!F.exists(url))
        let kept = try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)
        #expect(kept.contains { $0.hasPrefix("\(EraseRecordStore.fileName).corrupt-") })
    }

    // MARK: Helpers

    /// The chats that were there, by id.
    struct Old: Sendable {
        var packages: [String: URL]
        var count: Int { packages.count }
        private let ids: [String: String]

        fileprivate init(packages: [String: URL], in area: any DataArea) {
            self.packages = packages
            var ids: [String: String] = [:]
            for (id, package) in packages {
                ids[package.standardizedFileURL.path] = id
                ids[ConversationDeletion.markerURL(root: area.conversationsURL, conversationId: id).standardizedFileURL.path] = id
            }
            self.ids = ids
        }

        /// Without those made since, also by the app itself when the list was empty.
        func left(in area: any DataArea) -> Set<String> {
            Set(FDConvStore.packages(root: area.conversationsURL).compactMap(FDConvStore.conversationId(ofPackage:))).intersection(packages.keys)
        }

        /// Whose package or deletion marker `url` is.
        func id(at url: URL) -> String? { ids[url.standardizedFileURL.path] }
    }

    /// Everything a person makes while the old chats still go.
    @MainActor
    struct Made {
        let model: String
        let chat: Conversation.ID

        init(on device: SyncedDevice, in area: any DataArea) async throws {
            // Instead of the introduction, which the first chat after an erase is.
            ConversationManager.shouldShowGuideMessage = false
            let made = CloudModel(
                deviceId: Storage.deviceId, model_identifier: "new/model", endpoint: "https://new.example.invalid/v1/chat/completions", token: "new-key",
            )
            ModelManager.shared.insertCloudModel(made)
            await SmallFilesCoordinator.shared.waitForPendingWrites()
            model = made.id
            ModelManager.ModelIdentifier.defaultModelForConversation = made.id
            let id = ConversationManager.shared.createNewConversation {
                $0.update(\.title, to: "New chat")
                $0.update(\.shouldAutoRename, to: false)
            }.id
            chat = id
            let session = ConversationSessionManager.shared.session(for: id)
            await session.waitUntilOpen()
            ConvTest.append(session, .user, "New question")
            session.save()
            session.notifyMessagesDidChange()
            try await ConvTest.waitUntil(timeout: .seconds(30)) { EraseInBackgroundTests.messages(of: id, in: area) == ["New question"] }
            ConversationManager.shared.setRichEditorObject(identifier: id, .init(text: "Not sent yet"))
        }

        /// `isMoved`: the app may have made an empty chat there, before anything was.
        func expectIsThere(
            on device: SyncedDevice, in area: any DataArea, isMoved: Bool = false, sourceLocation: SourceLocation = #_sourceLocation,
        ) async {
            defer { ConversationManager.shared.setRichEditorObject(identifier: chat, .init(text: "Not sent yet")) }
            let empty = isMoved ? await EraseInBackgroundTests.emptyChats(on: device, in: area) : []
            #expect(empty.count <= 1, sourceLocation: sourceLocation)
            #expect(device.conversationIds(in: area).filter { !empty.contains($0) } == [chat.lowercased()], sourceLocation: sourceLocation)
            let titles = ConversationManager.shared.conversations.value.filter { !empty.contains($0.key.lowercased()) }.values.map(\.title)
            #expect(titles == ["New chat"], sourceLocation: sourceLocation)
            #expect(EraseInBackgroundTests.messages(of: chat, in: area) == ["New question"], sourceLocation: sourceLocation)
            #expect(ConversationManager.shared.getRichEditorObject(identifier: chat)?.text == "Not sent yet", sourceLocation: sourceLocation)
            #expect(ModelManager.shared.cloudModels.value.map(\.id) == [model], sourceLocation: sourceLocation)
            #expect(device.modelFiles(in: area).count == 1, sourceLocation: sourceLocation)
            #expect(device.secretStore.readModelSecret(for: model)?.token == "new-key", sourceLocation: sourceLocation)
            #expect(ModelManager.ModelIdentifier.defaultModelForConversation == model, sourceLocation: sourceLocation)
        }
    }

    /// What is on the disk at the moment the app is closed.
    @MainActor
    final class Disk {
        private let folders: [(place: URL, copy: URL)]
        private var failure: (any Error)?

        init(of device: SyncedDevice) throws {
            let copies = device.sandbox.folder.appendingPathComponent("closed-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: copies, withIntermediateDirectories: true)
            // The erase deletes the old database last.
            let oldDatabase = [AppEnvironment.current.legacyDatabase.databaseDir].filter(F.exists)
            folders = ([device.sandbox.directories.applicationSupport, device.sandbox.container] + oldDatabase).enumerated().map { index, place in
                (place, copies.appendingPathComponent("\(index)", isDirectory: true))
            }
            for folder in folders { try FileManager.default.copyItem(at: folder.place, to: folder.copy) }
        }

        func putBack() {
            do {
                for folder in folders {
                    if F.exists(folder.place) { try FileManager.default.removeItem(at: folder.place) }
                    try FileManager.default.moveItem(at: folder.copy, to: folder.place)
                }
                AppEnvironment.lookAgainForLegacyDatabase()
            } catch { failure = error }
        }

        func check() throws {
            if let failure { throw failure }
        }
    }

    /// "Erase All Data", with the app closed before the first file goes: what is on the disk then, once a list is kept that `isIt`.
    @MainActor
    static func closedAfterTheTap(_ device: SyncedDevice, _ isIt: (EraseRecord) -> Bool = { _ in true }) async throws -> Disk {
        let area = try #require(FDConvDataArea.activeArea)
        // It waits for every queue before it makes the list it erases by.
        let goOn = DispatchSemaphore(value: 0)
        DataAreaQueue.conversation("held").enqueue { _ = goOn.wait(timeout: .now() + 120) }
        defer { goOn.signal() }
        let erase = Task { try await DataMaintenance.eraseAllData() }
        try await ConvTest.waitUntil(timeout: .seconds(30)) { (try? EraseRecordStore.record(for: area, token: nil)).flatMap(\.self).map(isIt) ?? false }
        let kept = try #require(try EraseRecordStore.record(for: area, token: nil))
        try #require(kept.isOnlyAskedFor == true)
        let disk = try Disk(of: device)
        goOn.signal()
        try await erase.value
        return disk
    }

    /// Stops whoever first gets to one of the old chats once `after` of them are gone, or to `place`.
    final class Hold: @unchecked Sendable {
        private let isReached = OSAllocatedUnfairLock(initialState: false)
        private let goOn = DispatchSemaphore(value: 0)

        init(at place: @escaping @Sendable (URL) -> Bool) {
            DataAreaFiles.accessProbe = { [isReached, goOn] url in
                guard place(url) else { return }
                let isFirst = isReached.withLock { reached in
                    defer { reached = true }
                    return !reached
                }
                if isFirst { _ = goOn.wait(timeout: .now() + 120) }
            }
        }

        convenience init(at old: Old, after count: Int) {
            self.init { url in
                guard old.id(at: url) != nil, let progress = DataEraser.shared.latest else { return false }
                return progress.step == .conversations && progress.erased == count
            }
        }

        @MainActor
        func reached() async throws {
            try await ConvTest.waitUntil(timeout: .seconds(60)) { self.isReached.withLock { $0 } }
        }

        func end() {
            DataAreaFiles.accessProbe = nil
            goOn.signal()
        }
    }

    /// After the update from 5.x: what the old database had is moved, and `count` chats in all are in the list. Without
    /// `isSignedIn` iCloud is not there.
    @MainActor
    static func withChats(
        _ count: Int, _ label: String, isSynced: Bool, isSignedIn: Bool = true, puller: (any LegacyCloudKitPulling)? = nil,
        _ body: @MainActor (SyncedDevice, any DataArea, Old) async throws -> Void,
    ) async throws {
        try await SyncedDevice.with("erase-\(label)-\(isSynced)", puller: puller, oldDatabase: OldAppData.seed) { device in
            let probe = DataAreaFiles.accessProbe
            defer { DataAreaFiles.accessProbe = probe }
            SyncSettings.setSyncEnabled(isSynced)
            if !isSignedIn { device.account.withLock { $0 = .init(container: nil, token: nil) } }
            let area = try await device.launch()
            try #require(area.kind == (isSynced && isSignedIn ? .iCloud : .local) && device.conversationIds(in: area) == OldAppData.chatIds)
            for index in 0 ..< count - OldAppData.chatIds.count {
                try F.package(id: F.newId(), entries: ["Old \(index)"], root: area.conversationsURL, creationMs: F.creationMs - Int64(index) * 3_600_000)
            }
            await device.startAgain()
            try await ConvTest.waitUntil(timeout: .seconds(60)) { ConversationManager.shared.conversations.value.count == count }
            let packages = FDConvStore.packages(root: area.conversationsURL).compactMap { package in
                FDConvStore.conversationId(ofPackage: package).map { ($0, package) }
            }
            let opened = try #require(FDConvDataArea.activeArea)
            try await body(device, opened, Old(packages: Dictionary(uniqueKeysWithValues: packages), in: opened))
        }
    }

    static func packages(at container: URL?) -> [URL] {
        guard let container else { return [] }
        return FDConvStore.packages(root: container.appendingPathComponent("FlowDown/Conversations", isDirectory: true))
    }

    static func setLocked(_ isLocked: Bool, _ packages: [String: URL]) {
        for package in packages.values { try? FileManager.default.setAttributes([.immutable: isLocked], ofItemAtPath: package.path) }
    }

    /// The ones without a message that the app made. Those of `Old` have none either, but they have dates of long ago.
    @MainActor
    static func emptyChats(on device: SyncedDevice, in area: any DataArea) async -> [String] {
        await device.settle()
        return device.conversationIds(in: area).filter { id in
            guard messages(of: id, in: area).isEmpty, let chat = ConversationManager.shared.conversation(identifier: id) else { return false }
            return chat.creation.timeIntervalSinceNow > -600
        }
    }

    static func messages(of id: Conversation.ID, in area: any DataArea) -> [String] {
        guard let package = FDConvStore.existingPackage(conversationId: id, root: area.conversationsURL),
              let data = try? Data(contentsOf: ConversationPackage.jsonlURL(package: package))
        else { return [] }
        return ConversationFileContents.parse(data).lines.compactMap { line in
            guard !line.isErased, let entry = try? line.entry(), case let .message(.user(user)) = entry.body else { return nil }
            return FDConvDisplayRows.texts(user.content.blocks)
        }
    }
}
