import Combine
@preconcurrency @testable import FlowDown
import Foundation
import os
@testable import Storage
import Testing
import UIKit

/// "Erase All Data" on this device while iCloud is not there, closed before the end, and then iCloud is there: nothing in the list
/// goes into it, whenever the app is closed again, and what is new does.
@Suite(.serialized, .globalAppState)
struct EraseThenICloudTests {
    typealias F = DataAreaFixtures
    typealias E = EraseInBackgroundTests

    @Test @MainActor
    func `closed halfway, only what is new goes into iCloud at the next launch, and the rest is erased`() async throws {
        try await Self.closedHalfway("then-iCloud") { device, local, old, disk, made in
            let iCloud = try await Self.startSignedIn(device, from: disk)
            #expect(old.left(in: iCloud).isEmpty, "uploaded: \(old.left(in: iCloud).count) of \(old.count)")
            #expect(old.left(in: local).isEmpty)
            await made.expectIsThere(on: device, in: iCloud, isMoved: true)
            try await Self.expectNothingLeft(on: device)

            await device.startAgain()
            await made.expectIsThere(on: device, in: iCloud, isMoved: true)
        }
    }

    @Test @MainActor
    func `closed again while the rest is erased, nothing of it goes into iCloud at the launch after that`() async throws {
        try await Self.closedHalfway("closed-twice") { device, local, old, disk, made in
            let left = OSAllocatedUnfairLock<[URL]>(initialState: [])
            let hold = E.Hold { url in
                let packages = left.withLock { $0 }
                return packages.contains { url.standardizedFileURL.path == $0.path } && packages.count { F.exists($0) } == 3
            }
            defer { hold.end() }
            let second = Task { @MainActor in
                await device.startAgain {
                    Self.signIn(device, from: disk)
                    left.withLock { $0 = old.packages.values.filter(F.exists).map(\.standardizedFileURL) }
                }
            }
            try await hold.reached()
            let iCloud = try #require(FDConvDataArea.activeArea)
            try #require(iCloud.kind == .iCloud)
            #expect(old.left(in: iCloud).isEmpty, "at the second launch")
            #expect(!device.conversationIds(in: iCloud).contains(made.chat.lowercased()), "the rest is erased before anything goes into iCloud")
            let again = try E.Disk(of: device)
            hold.end()
            await second.value

            await device.startAgain { again.putBack() }
            try again.check()
            try await Self.waitUntilMoved(on: device)
            #expect(old.left(in: iCloud).isEmpty && old.left(in: local).isEmpty)
            await made.expectIsThere(on: device, in: iCloud, isMoved: true)
            try await Self.expectNothingLeft(on: device)
        }
    }

    @Test @MainActor
    func `closed while the models are erased, no model, server or chat goes into iCloud`() async throws {
        try await E.withChats(5, "then-iCloud-models", isSynced: true, isSignedIn: false) { device, local, old in
            let installed = DataMaintenance.localModelDirProvider().appendingPathComponent("Installed", isDirectory: true)
            try FileManager.default.createDirectory(at: installed, withIntermediateDirectories: true)
            let models = local.modelsURL.path
            let hold = E.Hold { $0.path.hasPrefix(models) && DataEraser.shared.latest?.step == .models }
            defer { hold.end() }
            let erase = Task { try await DataMaintenance.eraseAllData() }
            try await hold.reached()
            let disk = try E.Disk(of: device)
            hold.end()
            try await erase.value

            try FileManager.default.createDirectory(at: installed, withIntermediateDirectories: true)
            let past = Date(timeIntervalSinceNow: -3600)
            try FileManager.default.setAttributes([.creationDate: past, .modificationDate: past], ofItemAtPath: installed.path)
            let iCloud = try await Self.startSignedIn(device, from: disk)
            #expect(device.modelFiles(in: iCloud).isEmpty && device.modelFiles(in: local).isEmpty)
            for area in [iCloud, local] {
                #expect(DataAreaItems.list(in: area.mcpURL).isEmpty)
                #expect(old.left(in: area).isEmpty)
            }
            #expect(!F.exists(installed))
            #expect(ModelManager.shared.cloudModels.value.isEmpty && MCPService.shared.servers.value.isEmpty)
            try await Self.expectNothingLeft(on: device)
        }
    }

    /// Signed in while the app runs, before it went on with the list.
    @Test @MainActor
    func `signed in while the app is used, the rest is erased before anything goes into iCloud`() async throws {
        try await Self.closedHalfway("live") { device, local, old, disk, made in
            let list = EraseRecordStore.fileURL(for: local)
            defer { Self.setReadable(true, list) }
            await device.startAgain {
                disk.putBack()
                Self.setReadable(false, list)
            }
            try disk.check()
            try #require(FDConvDataArea.activeArea?.kind == .local && old.left(in: local).count == 5)
            Self.setReadable(true, list)

            let iCloud = try await device.changeAccount(container: device.sandbox.container, token: DataAreaSandbox.tokenA)
            try #require(iCloud.kind == .iCloud)
            #expect(old.left(in: iCloud).isEmpty && old.left(in: local).isEmpty)
            await made.expectIsThere(on: device, in: iCloud, isMoved: true)
            try await Self.expectNothingLeft(on: device)
        }
    }

    @Test @MainActor
    func `nothing goes into iCloud while the list cannot be read, and what cannot be erased yet stays on this device`() async throws {
        try await Self.closedHalfway("cannot-yet") { device, local, old, disk, made in
            let list = EraseRecordStore.fileURL(for: local)
            defer { Self.setReadable(true, list) }
            await device.startAgain {
                Self.signIn(device, from: disk)
                Self.setReadable(false, list)
            }
            let iCloud = try #require(FDConvDataArea.activeArea)
            try #require(iCloud.kind == .iCloud)
            try? await ConvTest.waitUntil(timeout: .seconds(2)) { !old.left(in: iCloud).isEmpty }
            #expect(old.left(in: iCloud).isEmpty, "the list cannot be read")
            Self.setReadable(true, list)

            let locked = Dictionary(uniqueKeysWithValues: old.packages.filter { F.exists($0.value) }.sorted { $0.key < $1.key }.prefix(1).map { ($0.key, $0.value) })
            defer { E.setLocked(false, locked) }
            E.setLocked(true, locked)
            await device.startAgain()
            try await Self.waitUntilMoved(made, on: device)
            #expect(old.left(in: iCloud).isEmpty && old.left(in: local) == Set(locked.keys))
            await made.expectIsThere(on: device, in: iCloud, isMoved: true)

            E.setLocked(false, locked)
            await device.startAgain()
            #expect(old.left(in: iCloud).isEmpty && old.left(in: local).isEmpty)
            await made.expectIsThere(on: device, in: iCloud, isMoved: true)
            try await Self.expectNothingLeft(on: device)
        }
    }

    enum Unreadable: CaseIterable, Sendable { case eraseList, moveRecord }

    @Test(arguments: Unreadable.allCases) @MainActor
    func `a move into iCloud that fails is tried again after longer and longer pauses, and ends by itself`(_ unreadable: Unreadable) async throws {
        try await Self.withUnreadable(unreadable, pauses: 0.2 ... 1) { device, iCloud, file, waited, placeholder in
            try FileManager.default.removeItem(at: placeholder)
            let tries = Self.tries(on: device)
            try await Task.sleep(for: .seconds(4))
            #expect((2 ... 8).contains(tries.all.count), "\(tries.all.count) in 4 s")
            #expect(!Self.isThere(waited, in: iCloud))
            Self.setReadable(true, file)
            try await Self.waitUntilMoved(on: device)
            #expect(Self.isThere(waited, in: iCloud))
        }
    }

    @Test @MainActor
    func `a move that waits for its next try begins at once when the app is in front again, and once for a download that arrives`() async throws {
        try await Self.withUnreadable(.eraseList, pauses: 60 ... 60) { device, iCloud, file, waited, placeholder in
            let monitor = DataAreaSyncStatusMonitor.shared
            monitor.start()
            try await Self.waitUntilIdle(device)
            let tries = Self.tries(on: device)
            monitor.refreshCountsOnly()
            try await Task.sleep(for: .milliseconds(500))
            #expect(tries.all.isEmpty, "nothing has changed")

            try FileManager.default.removeItem(at: placeholder)
            monitor.refreshCountsOnly()
            try await ConvTest.waitUntil { !tries.all.isEmpty }
            try await Task.sleep(for: .milliseconds(500))
            #expect(tries.all.count == 1)

            Self.setReadable(true, file)
            try await Task.sleep(for: .milliseconds(500))
            #expect(!Self.isThere(waited, in: iCloud))
            NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
            try await Self.waitUntilMoved(on: device)
            #expect(Self.isThere(waited, in: iCloud))
        }
    }

    @Test @MainActor
    func `what could not be erased and is written to since goes into iCloud after all`() async throws {
        try await Self.closedHalfway("written-since") { device, local, old, disk, made in
            let locked = old.packages
            defer { E.setLocked(false, locked) }
            await device.startAgain {
                Self.signIn(device, from: disk)
                E.setLocked(true, locked)
            }
            try disk.check()
            let iCloud = try #require(FDConvDataArea.activeArea)
            try await Self.waitUntilIdle(device)
            let left = old.left(in: local)
            try #require(iCloud.kind == .iCloud && left.count == 5 && old.left(in: iCloud).isEmpty)
            E.setLocked(false, locked)

            let writtenTo = try #require(left.min())
            let jsonl = try ConversationPackage.jsonlURL(package: #require(old.packages[writtenTo]))
            let entry = F.entry("Written since", ms: ConversationTimestamp.milliseconds(of: Date()))
            try ConversationFileWriter.appending(entry, to: Data(contentsOf: jsonl)).write(to: jsonl)

            await device.startAgain()
            try await Self.waitUntilMoved(on: device)
            #expect(old.left(in: iCloud) == [writtenTo] && old.left(in: local).isEmpty)
            #expect(device.conversationIds(in: iCloud).contains(made.chat.lowercased()))
            try await Self.expectNothingLeft(on: device)
        }
    }

    @Test @MainActor
    func `sync stays on while something on this device is still to be erased`() async throws {
        try await Self.closedHalfway("sync-off") { device, local, old, disk, made in
            let locked = old.packages
            defer { E.setLocked(false, locked) }
            await device.startAgain {
                Self.signIn(device, from: disk)
                E.setLocked(true, locked)
            }
            try disk.check()
            try await Self.waitUntilIdle(device)
            let iCloud = try #require(FDConvDataArea.activeArea)
            try #require(iCloud.kind == .iCloud && old.left(in: local).count == 5)

            await #expect(throws: DataMaintenanceError.notErasedYet) { try await device.setSync(false) }
            await device.settle()
            #expect(SyncSettings.isSyncEnabled && FDConvDataArea.activeArea?.identity == iCloud.identity)
            #expect(device.conversationIds(in: iCloud).contains(made.chat.lowercased()))
            #expect(!device.conversationIds(in: local).contains(made.chat.lowercased()), "nothing is copied yet")

            E.setLocked(false, locked)
            let opened = try await device.setSync(false)
            try #require(opened.kind == .local)
            #expect(old.left(in: opened).isEmpty)
            #expect(device.conversationIds(in: opened).contains(made.chat.lowercased()))
        }
    }

    @Test @MainActor
    func `a model that could not be erased and went into iCloud since goes with the next try`() async throws {
        try await E.withChats(3, "model-moved", isSynced: true) { device, iCloud, _ in
            let local = LocalDataArea(rootURL: device.sandbox.directories.localData, versions: FakeVersionProvider())
            let name = try #require(device.modelFiles(in: iCloud).first)
            let (waiting, inICloud) = (local.modelsURL.appendingPathComponent(name), iCloud.modelsURL.appendingPathComponent(name))
            try FileManager.default.createDirectory(at: local.modelsURL, withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: inICloud, to: waiting)
            try ICloudMoveStore.begin(
                from: local, to: iCloud.identity, token: DataAreaSandbox.tokenA, at: ICloudMoveStore.fileURL(in: device.sandbox.directories.local),
            )
            let opened = try #require(FDConvDataArea.activeResult)
            DataAreaSwitchCoordinator.shared.loadWaitingMove(for: opened, directories: device.sandbox.directories)
            let model = [name: waiting]
            defer { E.setLocked(false, model) }
            E.setLocked(true, model)
            await #expect(throws: (any Error).self) { try await DataMaintenance.eraseAllData() }
            E.setLocked(false, model)
            await device.settle()

            _ = try await device.changeAccount(container: device.sandbox.container, token: DataAreaSandbox.tokenA)
            try #require(F.exists(inICloud) && !F.exists(waiting))
            // As one that was changed since.
            let made = CloudModel(deviceId: Storage.deviceId, model_identifier: "new/model", endpoint: "https://new.example.invalid", token: "new-key")
            ModelManager.shared.insertCloudModel(made)
            await SmallFilesCoordinator.shared.waitForPendingWrites()

            try await DataEraser.shared.retry()
            await device.settle()
            #expect(!F.exists(inICloud))
            #expect(ModelManager.shared.cloudModels.value.map(\.id) == [made.id])
        }
    }

    // MARK: Made While iCloud Was Gone

    @Test @MainActor
    func `what was made on this device since goes into iCloud, and nothing else, when an erase there goes on`() async throws {
        try await Self.closedWithWaiting("made-since") { device, _, _, old, waited in
            let local = try #require(FDConvDataArea.activeArea)
            try #require(local.kind == .local && Self.isThere(waited, in: local))
            let made = try await E.Made(on: device, in: local)

            let iCloud = try await Self.startSignedIn(device)
            #expect(old.left(in: iCloud).isEmpty && !Self.isThere(waited, in: iCloud))
            await made.expectIsThere(on: device, in: iCloud, isMoved: true)
            try await Self.expectNothingLeft(on: device)

            await device.startAgain()
            await made.expectIsThere(on: device, in: iCloud, isMoved: true)
        }
    }

    @Test @MainActor
    func `what waited for iCloud and was changed since is not erased when an erase there goes on`() async throws {
        try await Self.closedWithWaiting("changed-since") { device, _, _, old, waited in
            let local = try #require(FDConvDataArea.activeArea)
            try #require(local.kind == .local && Self.isThere(waited, in: local))
            ModelManager.shared.editCloudModel(identifier: OldAppData.modelId) { $0.update(\.name, to: "Renamed since") }
            await SmallFilesCoordinator.shared.waitForPendingWrites()
            let package = try #require(FDConvStore.existingPackage(conversationId: waited, root: local.conversationsURL))
            let jsonl = ConversationPackage.jsonlURL(package: package)
            let entry = F.entry("Written since", ms: ConversationTimestamp.milliseconds(of: Date()))
            try ConversationFileWriter.appending(entry, to: Data(contentsOf: jsonl)).write(to: jsonl)

            let iCloud = try await Self.startSignedIn(device)
            let empty = await E.emptyChats(on: device, in: iCloud)
            #expect(device.conversationIds(in: iCloud).filter { !empty.contains($0) } == [waited] && !empty.contains(waited))
            #expect(old.left(in: iCloud).isEmpty && empty.count <= 1)
            #expect(ModelManager.shared.cloudModels.value.map(\.name) == ["Renamed since"])
            #expect(device.modelFiles(in: iCloud).count == 1)
            try await Self.expectNothingLeft(on: device)
        }
    }

    @Test @MainActor
    func `what cannot be erased yet is not named as another account's when sync is turned on`() async throws {
        try await Self.closedWithWaiting("not-of-another-account") { device, iCloud, _, _, waited in
            let local = try #require(FDConvDataArea.activeArea)
            let package = try #require(FDConvStore.existingPackage(conversationId: waited, root: local.conversationsURL))
            defer { E.setLocked(false, [waited: package]) }
            E.setLocked(true, [waited: package])
            device.account.withLock { $0 = .init(container: device.sandbox.container, token: DataAreaSandbox.tokenA) }
            let outcome = try await DataAreaSwitchCoordinator.shared.setSyncEnabled(true)
            await device.settle()
            guard case let .switched(area, report) = outcome else {
                Issue.record("\(outcome)")
                return
            }
            #expect(area.identity == iCloud.identity)
            #expect(Self.isThere(waited, in: local) && !Self.isThere(waited, in: area))
            #expect(report.waitingForOtherAccount == [] && outcome.notice == nil)
        }
    }

    @Test @MainActor
    func `closed right after the tap, what waits on this device for iCloud does not go there`() async throws {
        try await E.withChats(5, "tapped-waiting", isSynced: true) { device, iCloud, old in
            let waited = try Self.wait(on: device, for: iCloud).id
            let disk = try await E.closedAfterTheTap(device)
            let opened = try await Self.startSignedIn(device, from: disk)
            #expect(old.left(in: opened).isEmpty && !Self.isThere(waited, in: opened))
            #expect(device.modelFiles(in: opened).isEmpty)
            try await Self.expectNothingLeft(on: device)
        }
    }

    @Test @MainActor
    func `what came to wait for an account since goes into no other one when the rest is erased on this device`() async throws {
        try await Self.closedHalfway("waits-since") { device, local, old, disk, made in
            let locked = old.packages
            defer { E.setLocked(false, locked) }
            await device.startAgain {
                Self.signIn(device, from: disk)
                E.setLocked(true, locked)
            }
            try disk.check()
            try await Self.waitUntilMoved(made, on: device)
            let iCloud = try #require(FDConvDataArea.activeArea)
            try #require(iCloud.kind == .iCloud && old.left(in: local).count == 5)
            let waits = F.newId()
            try F.package(id: waits, entries: ["Waits"], root: local.conversationsURL)
            try ICloudMoveStore.begin(
                from: local, to: iCloud.identity, token: DataAreaSandbox.tokenA, at: ICloudMoveStore.fileURL(in: device.sandbox.directories.local),
            )
            E.setLocked(false, locked)

            let signedOut = try await device.changeAccount(container: nil, token: nil)
            #expect(signedOut.kind == .local && old.left(in: signedOut).isEmpty)
            let other = try await device.changeAccount(container: device.containerB, token: DataAreaSandbox.tokenB)
            try #require(other.kind == .iCloud && other.identity != iCloud.identity)
            #expect(!Self.isThere(waits, in: other) && Self.isThere(waits, in: local))
            let back = try await device.changeAccount(container: device.sandbox.container, token: DataAreaSandbox.tokenA)
            #expect(Self.isThere(waits, in: back))
            try await Self.expectNothingLeft(on: device)
        }
    }

    @Test @MainActor
    func `a database that was set aside and cannot be deleted keeps neither sync on nor what is copied away`() async throws {
        try await E.withChats(4, "set-aside-sync-off", isSynced: true, isSignedIn: false) { device, _, old in
            _ = try SetAsideDatabaseAppTests.setAside(on: device)
            let disk = try await E.closedAfterTheTap(device)
            let folder = try SetAsideDatabaseAppTests.setAside(on: device).directory
            func setLocked(_ isLocked: Bool) { try? FileManager.default.setAttributes([.immutable: isLocked], ofItemAtPath: folder.path) }
            defer { setLocked(false) }
            setLocked(true)
            let iCloud = try await Self.startSignedIn(device, from: disk)
            #expect(old.left(in: iCloud).isEmpty && F.exists(folder))
            let made = F.newId()
            try F.package(id: made, entries: ["Made since"], root: iCloud.conversationsURL)

            let local = try await device.setSync(false)
            try #require(local.kind == .local)
            #expect(old.left(in: local).isEmpty && Self.isThere(made, in: local))
            #expect(DataEraser.shared.latest?.step == .failed(left: 0))
            setLocked(false)
            try await DataEraser.shared.retry()
            await device.settle()
            #expect(!F.exists(folder) && Self.isThere(made, in: local))
        }
    }

    // MARK: Helpers

    /// A chat, and the model as it is there.
    @MainActor
    private static func wait(on device: SyncedDevice, for iCloud: any DataArea) throws -> (id: String, package: URL, model: URL) {
        let local = LocalDataArea(rootURL: device.sandbox.directories.localData, versions: FakeVersionProvider())
        let id = F.newId()
        let package = try F.package(id: id, entries: ["Waited"], root: local.conversationsURL)
        let name = try #require(device.modelFiles(in: iCloud).first)
        let model = local.modelsURL.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: local.modelsURL, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: iCloud.modelsURL.appendingPathComponent(name), to: model)
        try ICloudMoveStore.begin(
            from: local, to: iCloud.identity, token: DataAreaSandbox.tokenA, at: ICloudMoveStore.fileURL(in: device.sandbox.directories.local),
        )
        return (id, package, model)
    }

    /// iCloud is in use, a chat waits to go into it, and the app is started while one of the two files cannot be read. The chat is
    /// in iCloud too, and not downloaded.
    @MainActor
    private static func withUnreadable(
        _ unreadable: Unreadable, pauses: ClosedRange<TimeInterval>,
        _ body: @MainActor (_ device: SyncedDevice, _ iCloud: any DataArea, _ file: URL, _ waited: String, _ placeholder: URL) async throws -> Void,
    ) async throws {
        let saved = DataAreaSwitchCoordinator.movePauses
        defer { DataAreaSwitchCoordinator.movePauses = saved }
        DataAreaSwitchCoordinator.movePauses = pauses
        try await E.withChats(3, "unreadable-\(unreadable)", isSynced: true) { device, iCloud, _ in
            let (waited, package, _) = try wait(on: device, for: iCloud)
            let local = LocalDataArea(rootURL: device.sandbox.directories.localData, versions: FakeVersionProvider())
            let path = try #require(FDConvStore.relativePath(ofPackage: package, root: local.conversationsURL))
            let placeholder = try F.placeholder(for: iCloud.conversationsURL.appendingPathComponent(path))
            let list = EraseRecordStore.fileURL(for: iCloud)
            if unreadable == .eraseList { try Data("[]".utf8).write(to: list) }
            let file = unreadable == .eraseList ? list : ICloudMoveStore.fileURL(in: device.sandbox.directories.local)
            defer { setReadable(true, file) }
            await device.startAgain { setReadable(false, file) }
            let opened = try #require(FDConvDataArea.activeArea)
            try #require(opened.kind == .iCloud)
            try await body(device, opened, file, waited, placeholder)
        }
    }

    /// Each move looks up the folders first.
    @MainActor
    private static func tries(on device: SyncedDevice) -> DataAreaNotes<Void> {
        let tries = DataAreaNotes<Void>(), directories = device.sandbox.directories
        FDConvDataArea.directoriesProvider = {
            tries.add(())
            return directories
        }
        return tries
    }

    private static func isThere(_ id: String, in area: any DataArea) -> Bool {
        FDConvStore.existingPackage(conversationId: id, root: area.conversationsURL) != nil
    }

    /// iCloud is in use, and a chat and the model wait to go into it. Closed when the first of these was about to be erased, and
    /// opened again without iCloud.
    @MainActor
    private static func closedWithWaiting(
        _ label: String, _ body: @MainActor (SyncedDevice, any DataArea, E.Disk, E.Old, String) async throws -> Void,
    ) async throws {
        try await E.withChats(5, label, isSynced: true) { device, iCloud, old in
            let local = LocalDataArea(rootURL: device.sandbox.directories.localData, versions: FakeVersionProvider())
            let (waited, package, waitingModel) = try wait(on: device, for: iCloud)
            let either = [package, waitingModel].map(\.standardizedFileURL.path)
            let hold = E.Hold { url in
                guard either.contains(url.standardizedFileURL.path) else { return false }
                return (try? EraseRecordStore.record(for: iCloud, token: nil)).flatMap(\.self).map { $0.isOnlyAskedFor != true } ?? false
            }
            defer { hold.end() }
            let erase = Task { try await DataMaintenance.eraseAllData() }
            try await hold.reached()
            let disk = try E.Disk(of: device)
            hold.end()
            try await erase.value

            await device.startAgain {
                disk.putBack()
                device.account.withLock { $0 = .init(container: nil, token: nil) }
            }
            try disk.check()
            try #require(F.exists(waitingModel) && isThere(waited, in: local))
            try await body(device, iCloud, disk, old, waited)
        }
    }

    /// iCloud is not there. Closed after 7 of 12 chats were erased, and after something new was made.
    @MainActor
    private static func closedHalfway(
        _ label: String, _ body: @MainActor (SyncedDevice, any DataArea, E.Old, E.Disk, E.Made) async throws -> Void,
    ) async throws {
        try await E.withChats(12, label, isSynced: true, isSignedIn: false) { device, local, old in
            let hold = E.Hold(at: old, after: 7)
            defer { hold.end() }
            let erase = Task { try await DataMaintenance.eraseAllData() }
            try await hold.reached()
            let made = try await E.Made(on: device, in: local)
            let disk = try E.Disk(of: device)
            hold.end()
            try await erase.value
            try await body(device, local, old, disk, made)
        }
    }

    @MainActor
    private static func signIn(_ device: SyncedDevice, from disk: E.Disk?) {
        disk?.putBack()
        device.account.withLock { $0 = .init(container: device.sandbox.container, token: DataAreaSandbox.tokenA) }
    }

    @MainActor
    private static func startSignedIn(_ device: SyncedDevice, from disk: E.Disk? = nil) async throws -> any DataArea {
        await device.startAgain { signIn(device, from: disk) }
        try disk?.check()
        let area = try #require(FDConvDataArea.activeArea)
        try #require(area.kind == .iCloud)
        try await waitUntilMoved(on: device)
        return area
    }

    @MainActor
    private static func waitUntilMoved(on device: SyncedDevice) async throws {
        let record = ICloudMoveStore.fileURL(in: device.sandbox.directories.local)
        try await ConvTest.waitUntil(timeout: .seconds(30)) { !F.exists(record) }
        try await waitUntilIdle(device)
    }

    /// While something else stays on this device. Before the move begins nothing runs either.
    @MainActor
    private static func waitUntilMoved(_ made: E.Made, on device: SyncedDevice) async throws {
        try await ConvTest.waitUntil(timeout: .seconds(30)) { FDConvDataArea.activeArea.map { isThere(made.chat.lowercased(), in: $0) } ?? false }
        try await waitUntilIdle(device)
    }

    /// Something may still wait to go into iCloud.
    @MainActor
    private static func waitUntilIdle(_ device: SyncedDevice) async throws {
        await device.settle()
        try await ConvTest.waitUntil(timeout: .seconds(30)) { !DataAreaSwitchCoordinator.shared.isTransitioning }
        await device.settle()
    }

    @MainActor
    private static func expectNothingLeft(on device: SyncedDevice, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let local = LocalDataArea(rootURL: device.sandbox.directories.localData, versions: FakeVersionProvider())
        #expect(device.conversationIds(in: local).isEmpty, sourceLocation: sourceLocation)
        #expect(!F.exists(device.sandbox.directories.local.appendingPathComponent(EraseRecordStore.fileName)), sourceLocation: sourceLocation)
    }

    private static func setReadable(_ isReadable: Bool, _ file: URL) {
        try? FileManager.default.setAttributes([.posixPermissions: isReadable ? 0o644 : 0], ofItemAtPath: file.path)
    }
}
