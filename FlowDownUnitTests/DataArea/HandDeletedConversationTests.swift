import Combine
@preconcurrency @testable import FlowDown
import Foundation
import OrderedCollections
import os
import SQLite3
@testable import Storage
import Testing

/// Conversations whose packages the person deleted in Files, with no deletion marker: the app does not list or open them, and
/// nothing but "Migrate Data" makes them again. One that is only not downloaded is not deleted.
@Suite(.serialized, .globalAppState)
struct HandDeletedConversationTests {
    typealias F = DataAreaFixtures

    private static let older = OldAppData.chatIds[0]
    private static let newest = OldAppData.chatIds[1]

    // MARK: The Launch

    @Test @MainActor
    func `after the whole data folder was deleted the start lists none of its conversations and opens a new one`() async throws {
        try await SyncedDevice.with("gone-folder", oldDatabase: OldAppData.seed) { device in
            let area = try await Self.launch(device)
            for _ in 1 ... 2 {
                let start = await Self.start(device) { Self.deleteDataFolder(of: device) }
                #expect(start.listed.isDisjoint(with: OldAppData.chatIds), "listed: \(start.listed)")
                let selected = try #require(start.selected)
                #expect(!OldAppData.chatIds.contains(selected.lowercased()))
                #expect(ConversationSessionManager.shared.session(for: selected).engine?.openError == nil)
                Self.expectNothingBack(device, in: area, left: [])
            }
        }
    }

    @Test @MainActor
    func `the start opens a conversation that is there when the newest one was deleted`() async throws {
        try await SyncedDevice.with("gone-newest", oldDatabase: OldAppData.seed) { device in
            let area = try await Self.launch(device)
            let start = await Self.start(device) { try FileManager.default.removeItem(at: Self.package(Self.newest, in: area)) }
            #expect(start.selected == Self.older)
            #expect(start.listed == [Self.older])
            Self.expectNothingBack(device, in: area, left: [Self.older])
        }
    }

    @Test @MainActor
    func `control, a conversation that is only not downloaded is listed and opened`() async throws {
        try await SyncedDevice.with("gone-evicted", oldDatabase: OldAppData.seed) { device in
            let area = try await Self.launch(device)
            let start = await Self.start(device) { try Self.evict(Self.package(Self.newest, in: area)) }
            #expect(start.selected == Self.newest)
            #expect(start.listed == Set(OldAppData.chatIds))
            #expect(Self.idsInApp == OldAppData.chatIds)
        }
    }

    @Test @MainActor
    func `control, a conversation whose package got another name is listed and opened`() async throws {
        try await SyncedDevice.with("gone-renamed", oldDatabase: OldAppData.seed) { device in
            let area = try await Self.launch(device)
            let start = await Self.start(device) {
                let package = try Self.package(Self.newest, in: area)
                try FileManager.default.moveItem(at: package, to: package.deletingLastPathComponent().appendingPathComponent("My trip.fdconv", isDirectory: true))
            }
            #expect(start.selected == Self.newest)
            #expect(start.listed == Set(OldAppData.chatIds))
            #expect(Self.idsInApp == OldAppData.chatIds)
        }
    }

    // MARK: A Migration That Was Interrupted

    @Test @MainActor
    func `while the rest is still being moved, old conversations deleted since are not listed`() async throws {
        try await SyncedDevice.with("gone-interrupted", oldDatabase: OldAppData.seed) { device in
            let area = try await Self.launch(device)
            let stateURL = MigrationStateStore.fileURL(for: area)
            let start = await Self.start(device) {
                // The app was closed with the older one still to be moved.
                try MigrationStateStore.update(at: stateURL) { state in
                    state.conversationsCompleted = false
                    state.completedConversations[Self.older] = nil
                }
                Self.deleteDataFolder(of: device)
            }
            #expect(start.listed.contains(Self.older))
            #expect(!start.listed.contains(Self.newest))
            #expect(start.selected != Self.newest)
            Self.expectNothingBack(device, in: area, left: [Self.older])
        }
    }

    @Test @MainActor
    func `control, while the rest is still being moved a conversation that is not downloaded is listed`() async throws {
        try await SyncedDevice.with("gone-interrupted-evicted", oldDatabase: OldAppData.seed) { device in
            let area = try await Self.launch(device)
            let stateURL = MigrationStateStore.fileURL(for: area)
            let start = await Self.start(device) {
                try MigrationStateStore.update(at: stateURL) { $0.conversationsCompleted = false }
                try Self.evict(Self.package(Self.newest, in: area))
            }
            #expect(start.listed.contains(Self.newest))
            #expect(start.selected == Self.newest)
        }
    }

    // MARK: Switching Sync

    @Test @MainActor
    func `switching sync off and on brings back nothing that was deleted, and shows none of it`() async throws {
        try await SyncedDevice.with("gone-switch", oldDatabase: OldAppData.seed) { device in
            let area = try await Self.launch(device)
            _ = await Self.start(device) { try FileManager.default.removeItem(at: Self.package(Self.newest, in: area)) }
            for _ in 1 ... 2 {
                for isOn in [false, true] {
                    var active = area
                    let listed = try await Self.listed { active = try await device.setSync(isOn) }
                    #expect(active.kind == (isOn ? .iCloud : .local))
                    #expect(!listed.contains(Self.newest), "shown with sync \(isOn ? "on" : "off")")
                    Self.expectNothingBack(device, in: active, left: [Self.older])
                }
            }
            let start = await Self.start(device) {}
            #expect(start.listed == [Self.older] && start.selected == Self.older)
            Self.expectNothingBack(device, in: area, left: [Self.older])
        }
    }

    @Test @MainActor
    func `deleting all of them, then switching sync off and starting again brings back nothing`() async throws {
        try await SyncedDevice.with("gone-switch-all", oldDatabase: OldAppData.seed) { device in
            _ = try await Self.launch(device)
            _ = await Self.start(device) { Self.deleteDataFolder(of: device) }
            let local = try await device.setSync(false)
            Self.expectNothingBack(device, in: local, left: [])
            let start = await Self.start(device) {}
            #expect(start.listed.isDisjoint(with: OldAppData.chatIds))
            Self.expectNothingBack(device, in: local, left: [])
        }
    }

    @Test @MainActor
    func `deleting the data folder while the app runs and switching sync off at once brings back nothing`() async throws {
        try await SyncedDevice.with("gone-switch-running", oldDatabase: OldAppData.seed) { device in
            _ = try await Self.launch(device)
            Self.deleteDataFolder(of: device)
            let local = try await device.setSync(false)
            Self.expectNothingBack(device, in: local, left: [])
        }
    }

    /// What iCloud has said of the newest conversation when sync is turned off; there is nothing of it on this device.
    enum Listing: CaseIterable, Sendable {
        case outstanding
        case hasIt
        case doesNotHaveIt
    }

    @Test(arguments: Listing.allCases) @MainActor
    func `with sync turned off only what iCloud listed without is left out`(listing: Listing) async throws {
        let originalScanner = ConversationManager.makePackageScanner
        defer { ConversationManager.makePackageScanner = originalScanner }
        try await SyncedDevice.with("gone-switch-listing", oldDatabase: OldAppData.seed) { device in
            let area = try await Self.launch(device)
            let package = try Self.package(Self.newest, in: area)
            let path = package.pathComponents.suffix(3).joined(separator: "/")
            let iCloud = LateListing()
            _ = await Self.start(device) {
                ConversationManager.makePackageScanner = { $0.kind == .iCloud ? iCloud : DataAreaPackageScanners.make(for: $0) }
                try FileManager.default.removeItem(at: package)
            }
            try #require(iCloud.isStarted)
            switch listing {
            case .outstanding:
                break
            case .hasIt:
                iCloud.arrive(DataAreaDiscovery(packages: [
                    DataAreaPackageSnapshot(relativePath: path, packageURL: package, isDownloaded: false, jsonlSize: -1, jsonlMtimeMs: -1),
                ]))
            case .doesNotHaveIt:
                iCloud.arrive(DataAreaDiscovery())
                await device.settle()
            }
            let local = try await device.setSync(false)
            Self.expectNothingBack(device, in: local, left: listing == .doesNotHaveIt ? [Self.older] : OldAppData.chatIds)
        }
    }

    @Test @MainActor
    func `with sync turned off before iCloud has listed, what was deleted is left out once the listing is there`() async throws {
        let originalScanner = ConversationManager.makePackageScanner
        defer { ConversationManager.makePackageScanner = originalScanner }
        try await SyncedDevice.with("gone-switch-early", oldDatabase: OldAppData.seed) { device in
            let area = try await Self.launch(device)
            let iCloud = LateListing()
            _ = await Self.start(device) {
                ConversationManager.makePackageScanner = { $0.kind == .iCloud ? iCloud : DataAreaPackageScanners.make(for: $0) }
                try FileManager.default.removeItem(at: Self.package(Self.newest, in: area))
            }
            try #require(iCloud.isStarted && ConversationManager.shared.files.activeReconciler?.hasListed == false)
            DispatchQueue.global().asyncAfter(deadline: .now() + 1) { iCloud.arrive(DataAreaDiscovery()) }
            let local = try await device.setSync(false)
            Self.expectNothingBack(device, in: local, left: [Self.older])
        }
    }

    /// What this device can tell of a renamed package that is not downloaded when sync is turned off.
    enum Renamed: CaseIterable, Sendable {
        case knownFromBefore
        case downloadedInTime
        case unknown
    }

    @Test(arguments: Renamed.allCases) @MainActor
    func `with sync turned off a renamed conversation that is not downloaded brings back nothing that was deleted`(renamed: Renamed) async throws {
        try await SyncedDevice.with("gone-switch-renamed", oldDatabase: OldAppData.seed) { device in
            let area = try await Self.launch(device)
            let package = try Self.package(Self.older, in: area)
            let newPlace = package.deletingLastPathComponent().appendingPathComponent("My trip.fdconv", isDirectory: true)
            let placeholder = newPlace.deletingLastPathComponent().appendingPathComponent(DataAreaItems.placeholderName(for: newPlace.lastPathComponent))
            let inICloud = device.sandbox.container.appendingPathComponent("in-icloud", isDirectory: true)
            if renamed == .knownFromBefore {
                _ = await Self.start(device) { try FileManager.default.moveItem(at: package, to: newPlace) }
            }
            _ = await Self.start(device) {
                try FileManager.default.removeItem(at: Self.package(Self.newest, in: area))
                try FileManager.default.moveItem(at: renamed == .knownFromBefore ? newPlace : package, to: inICloud)
                _ = try F.placeholder(for: newPlace)
            }
            await Self.waitForListing(device)
            try #require(ConversationManager.shared.files.downloadingCount == 1)
            try #require(ConversationManager.shared.isConversationDownloading(Self.older) == (renamed == .knownFromBefore))
            if renamed == .downloadedInTime {
                DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
                    try? FileManager.default.moveItem(at: inICloud, to: newPlace)
                    try? FileManager.default.removeItem(at: placeholder)
                }
            }
            let local = try await device.setSync(false)
            // It may be the one that is missing: nothing is left out then.
            Self.expectNothingBack(device, in: local, left: renamed == .unknown ? OldAppData.chatIds : [Self.older])
        }
    }

    @Test @MainActor
    func `what is moved into iCloud before iCloud has listed takes nothing away that only iCloud has`() async throws {
        let originalScanner = ConversationManager.makePackageScanner
        defer { ConversationManager.makePackageScanner = originalScanner }
        try await SyncedDevice.with("gone-rest-of-move", oldDatabase: OldAppData.seed) { device in
            let area = try await Self.launch(device)
            let package = try Self.package(Self.newest, in: area)
            _ = await Self.start(device) { try Self.evict(package) }
            await Self.waitForListing(device)
            try #require(ConversationManager.shared.isConversationDownloading(Self.newest))

            let moved = F.newId()
            let record = ICloudMoveStore.fileURL(in: device.sandbox.directories.local)
            let iCloud = LateListing()
            _ = await Self.start(device) {
                ConversationManager.makePackageScanner = { $0.kind == .iCloud ? iCloud : DataAreaPackageScanners.make(for: $0) }
                try FileManager.default.removeItem(at: F.placeholder(for: package))
                let local = LocalDataArea(rootURL: device.sandbox.directories.localData, versions: FakeVersionProvider())
                try F.package(id: moved, entries: ["left"], root: local.conversationsURL, creationMs: F.creationMs)
                _ = try ICloudMoveStore.begin(from: local, to: area.identity, token: device.account.withLock { $0.token }, at: record)
            }
            try await ConvTest.waitUntil(timeout: .seconds(15)) { !FileManager.default.fileExists(atPath: record.path) }
            await DataAreaSwitchCoordinator.shared.runSerializedOperation {}
            await device.settle()
            try #require(iCloud.isStarted)
            #expect(ConversationManager.shared.conversations.value[moved] != nil, "moved")
            #expect(ConversationManager.shared.conversations.value[Self.newest] != nil, "only in iCloud")
            #expect(ConversationManager.shared.files.activeReconciler?.hasListed == false)

            let local = try await device.setSync(false)
            Self.expectNothingBack(device, in: local, left: OldAppData.chatIds)
        }
    }

    @Test @MainActor
    func `control, with sync turned off a conversation that was not downloaded is on this device`() async throws {
        try await SyncedDevice.with("gone-switch-evicted", oldDatabase: OldAppData.seed) { device in
            let area = try await Self.launch(device)
            _ = await Self.start(device) { try Self.evict(Self.package(Self.newest, in: area)) }
            let local = try await device.setSync(false)
            #expect(device.conversationIds(in: local) == OldAppData.chatIds)
            #expect(Self.idsInApp == OldAppData.chatIds)
        }
    }

    @Test @MainActor
    func `a start without iCloud in between brings back nothing that was deleted`() async throws {
        try await SyncedDevice.with("gone-offline", oldDatabase: OldAppData.seed) { device in
            let area = try await Self.launch(device)
            _ = await Self.start(device) { try FileManager.default.removeItem(at: Self.package(Self.newest, in: area)) }
            let signedIn = device.account.withLock { $0 }
            _ = await Self.start(device) { device.account.withLock { $0 = .init(container: nil, token: nil) } }
            try #require(FDConvDataArea.activeArea?.kind == .local)
            let start = await Self.start(device) { device.account.withLock { $0 = signedIn } }
            try #require(FDConvDataArea.activeArea?.kind == .iCloud)
            #expect(!start.listed.contains(Self.newest))
            Self.expectNothingBack(device, in: area, left: [Self.older])
        }
    }

    // MARK: Which Rows Go

    @Test
    func `rows stay while the container is not there, and for packages only iCloud has`() throws {
        try DataAreaSandbox.with("gone-rows") { sandbox in
            let area = try sandbox.setup(sandbox.environment(iCloud: true, syncEnabled: true)).area
            let ids = [F.newId(), F.newId(), F.newId()]
            let packages = try ids.enumerated().map {
                try F.package(id: $1, entries: ["e\($0)"], root: area.conversationsURL, creationMs: F.creationMs + Int64($0) * 1000)
            }
            let index = try ConversationIndex(fileURL: ConversationIndex.defaultFileURL(for: area), rootIdentity: area.identity)
            let reconciler = ConversationIndexReconciler(area: area, index: index)
            defer { reconciler.stop() }
            reconciler.reconcileDisk()
            try #require(Set(index.allEntries().map(\.id)) == Set(ids))

            // Seen in iCloud, no longer on this device.
            var evicted = try #require(try index.entry(id: ids[1]))
            evicted.isDownloaded = false
            try index.upsert(evicted)
            try FileManager.default.removeItem(at: packages[0])
            try FileManager.default.removeItem(at: packages[1])

            let away = sandbox.folder.appendingPathComponent("away", isDirectory: true)
            try FileManager.default.moveItem(at: sandbox.container, to: away)
            #expect(Set(reconciler.entriesWithPackage().map(\.id)) == Set(ids))
            try FileManager.default.moveItem(at: away, to: sandbox.container)
            #expect(Set(reconciler.entriesWithPackage().map(\.id)) == Set(ids[1...]))
            #expect(try Set(index.allEntries().map(\.id)) == Set(ids[1...]))
            #expect(area.deletionMarkers().isEmpty)
        }
    }

    /// The damage is found by what is looked at first after the start.
    @Test
    func `an index made again from the disk does not count as listed by iCloud`() throws {
        try DataAreaSandbox.with("gone-damaged-index") { sandbox in
            let area = try sandbox.setup(sandbox.environment(iCloud: true, syncEnabled: true)).area
            let id = F.newId()
            let package = try F.package(id: id, entries: ["e"], root: area.conversationsURL, creationMs: F.creationMs)
            let path = try #require(FDConvStore.relativePath(ofPackage: package, root: area.conversationsURL))
            let file = ConversationIndex.defaultFileURL(for: area)
            let index = try ConversationIndex(fileURL: file, rootIdentity: area.identity)
            let reconciler = ConversationIndexReconciler(area: area, index: index, scanner: LateListing())
            defer { reconciler.stop() }
            reconciler.reconcileDisk()
            try #require(try index.entry(id: id) != nil && !reconciler.hasListed)

            for wasListed in [false, true] {
                if wasListed { reconciler.reconcile(discovery: DataAreaDiscovery()) }
                try #require(reconciler.hasListed == wasListed)
                let rebuilds = index.rebuildCount
                try Self.damage(file)
                reconciler.reconcile(delta: DataAreaDelta(removedPaths: [path]))
                try #require(index.rebuildCount == rebuilds + 1)
                #expect(!reconciler.hasListed, "listed before the damage: \(wasListed)")
            }
        }
    }

    // MARK: Helpers

    /// Another connection empties the log into the file, so that what is open reads the file again: it is no database any more.
    private static func damage(_ file: URL) throws {
        var other: OpaquePointer?
        let isOpen = sqlite3_open(file.path, &other) == SQLITE_OK
        let isWritten = isOpen && sqlite3_exec(other, "PRAGMA user_version = 99; PRAGMA wal_checkpoint(TRUNCATE)", nil, nil, nil) == SQLITE_OK
        sqlite3_close(other)
        try #require(isWritten)
        let size = try #require(FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int)
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.write(contentsOf: Data(repeating: 0x5A, count: size))
    }

    /// iCloud's listing, which comes when the test says so.
    private final class LateListing: DataAreaPackageScanner {
        private let onUpdate = OSAllocatedUnfairLock<(@Sendable (DataAreaDiscovery) -> Void)?>(initialState: nil)

        var isStarted: Bool { onUpdate.withLock { $0 != nil } }
        func scan() -> DataAreaDiscovery { DataAreaDiscovery() }
        func start(onUpdate update: @escaping @Sendable (DataAreaDiscovery) -> Void, onDelta _: @escaping @Sendable (DataAreaDelta) -> Void) {
            onUpdate.withLock { $0 = update }
        }

        func triggerScan() {}
        func stop() { onUpdate.withLock { $0 = nil } }
        func arrive(_ discovery: DataAreaDiscovery) { onUpdate.withLock { $0 }?(discovery) }
    }

    private struct Start {
        var selected: Conversation.ID?
        /// Every old conversation that was in the list at any moment.
        var listed: Set<String>
    }

    @MainActor
    private static func launch(_ device: SyncedDevice) async throws -> any DataArea {
        let area = try await device.launch()
        try #require(area.kind == .iCloud && device.conversationIds(in: area) == OldAppData.chatIds)
        return area
    }

    /// Starts the app after `whileClosed`.
    @MainActor
    private static func start(_ device: SyncedDevice, whileClosed: () throws -> Void) async -> Start {
        var selected: Conversation.ID?
        var failure: Error?
        let listed = await listed {
            selected = await device.startAgain {
                do { try whileClosed() } catch { failure = error }
            }
        }
        if let failure { Issue.record(failure) }
        return Start(selected: selected, listed: listed)
    }

    /// The first look at the disk is made on the scanner's own queue, which `settle` does not know.
    @MainActor
    private static func waitForListing(_ device: SyncedDevice) async {
        await ConversationManager.shared.files.activeReconciler?.waitForListing(timeout: 30)
        await device.settle()
    }

    @MainActor
    private static func listed(during work: () async throws -> Void) async rethrows -> Set<String> {
        let shown = DataAreaNotes<String>()
        let watching = ConversationManager.shared.conversations.dropFirst().sink { list in
            for id in list.keys { shown.add(id.lowercased()) }
        }
        defer { watching.cancel() }
        try await work()
        return Set(shown.all).intersection(OldAppData.chatIds)
    }

    @MainActor
    private static var idsInApp: [String] { ConversationManager.shared.conversations.value.keys.map { $0.lowercased() }.sorted() }

    @MainActor
    private static func expectNothingBack(_ device: SyncedDevice, in area: any DataArea, left: [String], sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(device.conversationIds(in: area).filter(OldAppData.chatIds.contains) == left, sourceLocation: sourceLocation)
        #expect(idsInApp.filter(OldAppData.chatIds.contains) == left, sourceLocation: sourceLocation)
        #expect(area.deletionMarkers().isEmpty, "no marker for what the person deleted", sourceLocation: sourceLocation)
    }

    @MainActor
    private static func deleteDataFolder(of device: SyncedDevice) {
        try? FileManager.default.removeItem(at: device.sandbox.container.appendingPathComponent("FlowDown", isDirectory: true))
    }

    private static func package(_ id: String, in area: any DataArea) throws -> URL {
        try #require(FDConvStore.existingPackage(conversationId: id, root: area.conversationsURL))
    }

    private static func evict(_ package: URL) throws {
        try FileManager.default.removeItem(at: package)
        try F.placeholder(for: package)
    }
}
