import Combine
@preconcurrency @testable import FlowDown
import Foundation
import os
@testable import Storage
import Testing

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
            try await Self.waitUntilMoved(on: device)
            #expect(old.left(in: iCloud).isEmpty && old.left(in: local) == Set(locked.keys))
            await made.expectIsThere(on: device, in: iCloud, isMoved: true)

            E.setLocked(false, locked)
            await device.startAgain()
            #expect(old.left(in: iCloud).isEmpty && old.left(in: local).isEmpty)
            await made.expectIsThere(on: device, in: iCloud, isMoved: true)
            try await Self.expectNothingLeft(on: device)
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

    // MARK: Helpers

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
            let waited = F.newId()
            let package = try F.package(id: waited, entries: ["Waited"], root: local.conversationsURL).standardizedFileURL.path
            let model = try #require(device.modelFiles(in: iCloud).first)
            let waitingModel = local.modelsURL.appendingPathComponent(model)
            try FileManager.default.createDirectory(at: local.modelsURL, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: iCloud.modelsURL.appendingPathComponent(model), to: waitingModel)
            try ICloudMoveStore.begin(
                from: local, to: iCloud.identity, token: DataAreaSandbox.tokenA, at: ICloudMoveStore.fileURL(in: device.sandbox.directories.local),
            )

            let list = EraseRecordStore.fileURL(for: iCloud)
            let either = [package, waitingModel.standardizedFileURL.path]
            let hold = E.Hold { either.contains($0.standardizedFileURL.path) && F.exists(list) }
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
        try await ConvTest.waitUntil(timeout: .seconds(30)) { !F.exists(record) && !DataAreaSwitchCoordinator.shared.isTransitioning }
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
