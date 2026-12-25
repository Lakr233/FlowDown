import Combine
@preconcurrency @testable import FlowDown
import Foundation
import OrderedCollections
import os
@testable import Storage
import Testing

/// The app is closed while iCloud Sync is switched: none of its code runs any more, and the next start has only the files and the
/// stored choice.
@Suite(.serialized, .globalAppState)
struct ClosedWhileSwitchingTests {
    typealias F = DataAreaFixtures

    // MARK: Turning Sync Off

    @Test @MainActor
    func `every conversation is there at the next start whenever the app is closed while sync is turned off`() async throws {
        try await Self.onDevice("closed-off") { device in
            let (chats, moments) = try await Self.turnOff(device)
            let inICloud = DataAreaSandbox.snapshot(of: Self.conversations(of: device, .iCloud))
            for moment in moments {
                try await Self.start(device, from: moment)
                let area = try #require(FDConvDataArea.activeArea)
                #expect(Self.shown == chats, "\(moment), then \(area.kind) is open")
                #expect(device.conversationIds(in: area) == chats, "\(moment), then \(area.kind) is open")
                #expect(SyncSettings.isSyncEnabled == (area.kind == .iCloud), "\(moment)")
                #expect(DataAreaSandbox.snapshot(of: Self.conversations(of: device, .iCloud)) == inICloud, "\(moment)")

                // Nothing of a copy that ended halfway is left, and nothing goes on waiting.
                try? await ConvTest.waitUntil(timeout: .seconds(15)) { !Self.hasRecord(device) }
                #expect(!Self.hasRecord(device), "\(moment)")
                if area.kind == .iCloud { #expect(Self.ids(in: .local, of: device) == [], "\(moment)") }
            }
        }
    }

    @Test @MainActor
    func `what was deleted in Files stays deleted whenever the app is closed while sync is turned off`() async throws {
        try await Self.onDevice("closed-off-deleted", oldDatabase: OldAppData.seed) { device in
            let area = try await device.launch()
            try #require(area.kind == .iCloud && device.conversationIds(in: area) == OldAppData.chatIds)
            let deleted = try #require(FDConvStore.existingPackage(conversationId: OldAppData.chatIds[1], root: area.conversationsURL))
            await device.startAgain { try? FileManager.default.removeItem(at: deleted) }
            try #require(Self.shown == [OldAppData.chatIds[0]])

            for moment in try await Self.moments(of: device, turning: .local) {
                try await Self.start(device, from: moment)
                #expect(Self.shown == [OldAppData.chatIds[0]], "\(moment)")
                let area = try #require(FDConvDataArea.activeArea)
                #expect(device.conversationIds(in: area) == [OldAppData.chatIds[0]], "\(moment)")
            }
        }
    }

    @Test @MainActor
    func `what is deleted in Files after sync could not be turned off does not come back`() async throws {
        try await Self.onDevice("closed-off-then-deleted") { device in
            let (chats, moments) = try await Self.turnOff(device)
            try await Self.start(device, from: Self.halfway(moments))
            let iCloud = try #require(FDConvDataArea.activeArea)
            try #require(iCloud.kind == .iCloud)
            try? await ConvTest.waitUntil(timeout: .seconds(15)) { !Self.hasRecord(device) }

            // The first one is copied first.
            let deleted = try #require(FDConvStore.packages(root: iCloud.conversationsURL).first)
            let id = try #require(FDConvStore.conversationId(ofPackage: deleted))
            await device.startAgain { try? FileManager.default.removeItem(at: deleted) }
            let local = try await device.setSync(false)
            #expect(device.conversationIds(in: local) == chats.filter { $0 != id })
        }
    }

    @Test @MainActor
    func `what is deleted or renamed in Files before the next start is not made again from the copy`() async throws {
        try await Self.onDevice("closed-off-by-hand") { device in
            let (chats, moments) = try await Self.turnOff(device)
            let halfway = try Self.halfway(moments)
            let iCloud = Self.conversations(of: device, .iCloud)
            // The first one is copied first.
            let package = try #require(FDConvStore.packages(root: iCloud).first)
            let id = try #require(FDConvStore.conversationId(ofPackage: package))
            let path = try #require(FDConvStore.relativePath(ofPackage: package, root: iCloud))
            let copy = Self.conversations(of: device, .local).appendingPathComponent(path, isDirectory: true)
            let renamed = package.deletingLastPathComponent().appendingPathComponent("My Chat.fdconv", isDirectory: true)
            let manager = FileManager.default
            let changes: [(name: String, left: [String], make: () throws -> Void)] = [
                ("deleted", chats.filter { $0 != id }, { try manager.removeItem(at: package) }),
                ("renamed", chats, { try manager.moveItem(at: package, to: renamed) }),
                ("the whole folder deleted", [], { try manager.removeItem(at: iCloud.deletingLastPathComponent()) }),
            ]
            for change in changes {
                try await Self.start(device, from: halfway) {
                    try #require(F.exists(copy))
                    try change.make()
                }
                try await Self.expectNothingLeft(device, change.name)
                // The app makes a new one when none is left.
                #expect(Self.ids(in: .iCloud, of: device).filter(chats.contains) == change.left, "\(change.name)")
                #expect(Self.shown.filter(chats.contains) == change.left, "\(change.name)")
            }
        }
    }

    @Test @MainActor
    func `what waited on this device before the copy still goes into iCloud`() async throws {
        try await Self.onDevice("closed-off-waiting") { device in
            let chats = try Self.makeChats(3, in: .iCloud, of: device)
            await device.startAgain()
            let area = try #require(FDConvDataArea.activeArea)
            let package = try #require(FDConvStore.packages(root: area.conversationsURL).first)
            let inBoth = try #require(FDConvStore.conversationId(ofPackage: package))

            // One of them is in iCloud, too, with less in it.
            let local = LocalDataArea(rootURL: device.sandbox.directories.localData, versions: FakeVersionProvider())
            let onlyHere = try Self.makeChats(1, in: .local, of: device)
            let longer = try F.package(id: inBoth, entries: ["Chat 0", "Said offline"], root: local.conversationsURL)
            try #require(longer.lastPathComponent == package.lastPathComponent)
            try ICloudMoveStore.begin(from: local, to: area.identity, token: DataAreaSandbox.tokenA, at: Self.record(of: device))

            let copied = try await Self.copied(Self.moments(of: device, turning: .local))
            try await Self.start(device, from: copied) { try FileManager.default.removeItem(at: area.rootURL) }
            try await Self.expectNothingLeft(device)
            #expect(Self.ids(in: .iCloud, of: device).filter((chats + onlyHere).contains) == (onlyHere + [inBoth]).sorted())
            #expect(try String(contentsOf: ConversationPackage.jsonlURL(package: package), encoding: .utf8).contains("Said offline"))
        }
    }

    @Test @MainActor
    func `nothing of the copy stays on this device when sync could not be turned off`() async throws {
        try await Self.onDevice("off-fails") { device in
            let chats = try Self.makeChats(3, in: .iCloud, of: device)
            await device.startAgain()
            let state = device.sandbox.directories.state.path
            defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: state) }
            try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: state)
            await #expect(throws: (any Error).self) { _ = try await device.setSync(false) }
            try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: state)

            #expect(SyncSettings.isSyncEnabled && FDConvDataArea.activeArea?.kind == .iCloud)
            #expect(Self.shown == chats)
            #expect(Self.ids(in: .local, of: device) == [])
            #expect(!Self.hasRecord(device))
            #expect(await DataAreaSyncStatusMonitor.shared.refreshNow() == .synced)

            // Deleted in Files since: it is not shown the next time either.
            let package = try #require(FDConvStore.packages(root: Self.conversations(of: device, .iCloud)).first)
            let id = try #require(FDConvStore.conversationId(ofPackage: package))
            try FileManager.default.removeItem(at: package)
            let local = try await device.setSync(false)
            #expect(device.conversationIds(in: local) == chats.filter { $0 != id })
        }
    }

    @Test @MainActor
    func `files that cannot be read keep nothing waiting and stay as they are`() async throws {
        try await Self.onDevice("closed-off-unreadable") { device in
            let iCloud = Self.conversations(of: device, .iCloud)
            _ = try Self.makeChats(3, in: .iCloud, of: device)
            let jsonl = try ConversationPackage.jsonlURL(package: #require(FDConvStore.packages(root: iCloud).last))
            var lines = try String(contentsOf: jsonl, encoding: .utf8).components(separatedBy: "\n")
            lines[0] = "no header"
            try Data(lines.joined(separator: "\n").utf8).write(to: jsonl)
            let server = iCloud.deletingLastPathComponent().appendingPathComponent("MCP/\(F.newId()).fdmcp")
            try FileManager.default.createDirectory(at: server.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("of a later version".utf8).write(to: server)
            await device.startAgain()
            let before = try [jsonl, server].map { try Data(contentsOf: $0) }

            let copied = try await Self.copied(Self.moments(of: device, turning: .local))
            try await Self.start(device, from: copied) {
                let root = device.sandbox.directories.localData
                try #require(F.exists(root.appendingPathComponent("MCP/\(server.lastPathComponent)")))
                try #require(FDConvStore.packages(root: root.appendingPathComponent("Conversations")).count == 3)
            }
            try await Self.expectNothingLeft(device)
            #expect(!F.exists(device.sandbox.directories.localData.appendingPathComponent("MCP/\(server.lastPathComponent)")))
            #expect(try [jsonl, server].map { try Data(contentsOf: $0) } == before)
            #expect(await DataAreaSyncStatusMonitor.shared.refreshNow() == .synced)
        }
    }

    /// 707 copied the attachments first.
    @Test @MainActor
    func `a folder 707 left without its conversation keeps nothing waiting once sync is turned on`() async throws {
        try await Self.onDevice("closed-off-707") { device in
            SyncSettings.setSyncEnabled(false)
            let chats = try (Self.makeChats(2, in: .iCloud, of: device) + Self.makeChats(1, in: .local, of: device)).sorted()
            let iCloud = Self.conversations(of: device, .iCloud)
            let package = try #require(FDConvStore.packages(root: iCloud).last)
            let path = try #require(FDConvStore.relativePath(ofPackage: package, root: iCloud))
            let begun = Self.conversations(of: device, .local).appendingPathComponent(path, isDirectory: true)
            try FileManager.default.createDirectory(at: begun, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: package.appendingPathComponent("attachments"), to: begun.appendingPathComponent("attachments"))

            await device.startAgain()
            let area = try await device.setSync(true)
            try await Self.expectNothingLeft(device)
            #expect(device.conversationIds(in: area) == chats)
            #expect(Self.shown == chats)
        }
    }

    @Test @MainActor
    func `this version and 707 read the record of the other`() async throws {
        /// `ICloudMoveRecord` of 707.
        struct Record: Codable, Equatable {
            struct Account: Codable, Equatable {
                var token: Data?
                var items: Set<String>
                var hasMergedMarkers: Bool?
            }

            var version: Int
            var accounts: [String: Account]
        }
        try await Self.onDevice("closed-off-record") { device in
            let (chats, moments) = try await Self.turnOff(device)
            let halfway = try Self.halfway(moments)
            try await Self.start(device, from: halfway) {
                let url = Self.record(of: device)
                let new = try #require(try ICloudMoveStore.read(from: url)?.accounts.values.first)
                #expect(new.copied == new.items)
                let old = try JSONDecoder().decode(Record.self, from: Data(contentsOf: url))
                #expect(old.version == 1 && old.accounts.count == 1)
                #expect(old.accounts.values.first == .init(token: new.token, items: new.items, hasMergedMarkers: true))
                #expect(new.items.count == chats.count)
                // As 707 writes it again.
                try JSONEncoder().encode(old).write(to: url)
                let again = try #require(try ICloudMoveStore.read(from: url)?.accounts.values.first)
                #expect(again.items == new.items && again.copied == nil)
            }
            try await Self.expectNothingLeft(device)
            #expect(Self.shown == chats)
            #expect(Self.ids(in: .iCloud, of: device) == chats)
        }
    }

    @Test @MainActor
    func `nothing of a copy that ended halfway goes into the iCloud of another account`() async throws {
        try await Self.onDevice("closed-off-other-account") { device in
            let (chats, moments) = try await Self.turnOff(device)
            let halfway = try Self.halfway(moments)
            try await Self.start(device, from: halfway) { device.account.withLock { $0 = .init(container: nil, token: nil) } }
            try #require(FDConvDataArea.activeArea?.kind == .local)
            let other = try await device.changeAccount(container: device.containerB, token: DataAreaSandbox.tokenB)
            try #require(other.kind == .iCloud)
            #expect(device.conversationIds(in: other) == [])

            // Back in the first one.
            let own = try await device.changeAccount(container: device.sandbox.container, token: DataAreaSandbox.tokenA)
            #expect(device.conversationIds(in: own) == chats)
            #expect(Self.shown == chats)
        }
    }

    /// Signed out, the halfway copies are the data in use. Once sync is turned off, they belong to this device.
    @Test @MainActor
    func `what is on this device when sync is turned off goes into the next iCloud, whoever's it is`() async throws {
        try await Self.onDevice("closed-off-signed-out") { device in
            let (_, moments) = try await Self.turnOff(device)
            try await Self.start(device, from: Self.halfway(moments)) { device.account.withLock { $0 = .init(container: nil, token: nil) } }
            try #require(FDConvDataArea.activeArea?.kind == .local)
            let copied = Self.shown
            try #require(!copied.isEmpty)

            // While the record cannot be removed, sync stays on.
            let record = Self.record(of: device).path
            defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: record) }
            try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: record)
            await #expect(throws: (any Error).self) { _ = try await device.setSync(false) }
            #expect(SyncSettings.isSyncEnabled && Self.shown == copied)
            try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: record)

            _ = try await device.setSync(false)
            #expect(!Self.hasRecord(device))
            #expect(Self.shown == copied)
            let signedIn = try await device.changeAccount(container: device.containerB, token: DataAreaSandbox.tokenB)
            try #require(signedIn.kind == .local)
            let other = try await device.setSync(true)
            try #require(other.kind == .iCloud)
            #expect(device.conversationIds(in: other) == copied)
            #expect(Self.shown == copied)
            #expect(Self.ids(in: .local, of: device) == [])
        }
    }

    /// Without the record a halfway copy is taken for data of this device: what is deleted in iCloud later would come back.
    @Test @MainActor
    func `sync stays on when what is about to be copied cannot be recorded`() async throws {
        try await Self.onDevice("off-no-record") { device in
            let chats = try Self.makeChats(3, in: .iCloud, of: device)
            await device.startAgain()
            // As with a full disk, it can be read and not written.
            let record = Self.record(of: device)
            defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: record.path) }
            try JSONEncoder().encode(ICloudMoveRecord()).write(to: record)
            try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: record.path)
            await #expect(throws: (any Error).self) { _ = try await device.setSync(false) }

            #expect(SyncSettings.isSyncEnabled && FDConvDataArea.activeArea?.kind == .iCloud)
            #expect(Self.shown == chats)
            #expect(Self.ids(in: .local, of: device) == [])
            #expect(await DataAreaSyncStatusMonitor.shared.refreshNow() == .synced)

            try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: record.path)
            let local = try await device.setSync(false)
            #expect(local.kind == .local && device.conversationIds(in: local) == chats)
            #expect(!Self.hasRecord(device))
        }
    }

    @Test @MainActor
    func `a conversation of which only the folder was made keeps nothing waiting`() async throws {
        try await Self.onDevice("closed-off-folder-only") { device in
            let (chats, moments) = try await Self.turnOff(device)
            let halfway = try Self.halfway(moments)
            let copied = halfway.folder.appendingPathComponent("appSupport/\(Self.path(of: Self.conversations(of: device, .local), in: device))")
            let last = try #require(FDConvStore.packages(root: Self.conversations(of: device, .iCloud)).last)
            let path = try #require(FDConvStore.relativePath(ofPackage: last, root: Self.conversations(of: device, .iCloud)))
            let begun = copied.appendingPathComponent(path, isDirectory: true)
            try #require(!F.exists(begun))
            try FileManager.default.createDirectory(at: begun, withIntermediateDirectories: true)

            try await Self.start(device, from: halfway)
            try? await ConvTest.waitUntil(timeout: .seconds(15)) { !Self.hasRecord(device) }
            #expect(!Self.hasRecord(device))
            #expect(Self.shown == chats)
            #expect(await DataAreaSyncStatusMonitor.shared.refreshNow() == .synced)
        }
    }

    @Test @MainActor
    func `the settings page shows sync as off while it is turned off`() async throws {
        try await Self.onDevice("off-page") { device in
            _ = try Self.makeChats(2, in: .iCloud, of: device)
            await device.startAgain()
            let isCopying = OSAllocatedUnfairLock(initialState: false)
            let goOn = DispatchSemaphore(value: 0)
            defer {
                DataAreaFiles.accessProbe = nil
                goOn.signal()
            }
            let copy = Self.conversations(of: device, .local).standardizedFileURL.path
            DataAreaFiles.accessProbe = { url in
                guard url.standardizedFileURL.path.hasPrefix(copy), url.pathExtension == "fdconv" else { return }
                let isFirst = isCopying.withLock { copying in
                    defer { copying = true }
                    return !copying
                }
                if isFirst { _ = goOn.wait(timeout: .now() + 60) }
            }
            let switching = Task { try await device.setSync(false) }
            try await ConvTest.waitUntil(timeout: .seconds(30)) { isCopying.withLock { $0 } }

            #expect(SyncSettings.isSyncEnabled)
            let page = SettingController.SettingContent.DataControlController()
            page.loadViewIfNeeded()
            #expect(page.syncToggleRow?.boolValue == false)
            #expect(page.syncToggleRow?.switchView.isEnabled == false)
            page.syncToggleRow?.boolValue = true
            page.beginAppearanceTransition(true, animated: false)
            page.endAppearanceTransition()
            #expect(page.syncToggleRow?.boolValue == false)

            DataAreaFiles.accessProbe = nil
            goOn.signal()
            _ = try await switching.value
            #expect(!SyncSettings.isSyncEnabled)
            try await ConvTest.waitUntil { page.syncToggleRow?.switchView.isEnabled == true }
            #expect(page.syncToggleRow?.boolValue == false)
        }
    }

    // MARK: Turning Sync On

    @Test @MainActor
    func `every conversation is there at the next start whenever the app is closed while sync is turned on`() async throws {
        try await Self.onDevice("closed-on") { device in
            SyncSettings.setSyncEnabled(false)
            let chats = try (Self.makeChats(4, in: .local, of: device) + Self.makeChats(1, in: .iCloud, of: device)).sorted()
            await device.startAgain()
            try #require(FDConvDataArea.activeArea?.kind == .local && Self.shown.count == 4)

            for moment in try await Self.moments(of: device, turning: .iCloud) {
                try await Self.start(device, from: moment)
                let area = try #require(FDConvDataArea.activeArea)
                try #require(area.kind == .iCloud, "\(moment)")
                try? await ConvTest.waitUntil(timeout: .seconds(15)) { !Self.hasRecord(device) }
                await DataAreaSwitchCoordinator.shared.runSerializedOperation {}
                await device.settle()
                #expect(!Self.hasRecord(device), "\(moment)")
                #expect(Self.shown == chats, "\(moment)")
                #expect(device.conversationIds(in: area) == chats, "\(moment)")
                #expect(Self.ids(in: .local, of: device) == [], "\(moment)")
            }
        }
    }

    // MARK: Another Account

    /// A switch in A's iCloud ended halfway, and B is signed in at the next start: the two ways to what is left that the notice names.
    @Test(arguments: [DataAreaKind.local, .iCloud]) @MainActor
    func `what belongs to another account is named when sync is turned on, and is there again without sync or in that account`(
        _ target: DataAreaKind,
    ) async throws {
        try await Self.onDevice("closed-then-other-account") { device in
            SyncSettings.setSyncEnabled(target == .local)
            let chats = try Self.makeChats(4, in: target == .local ? .iCloud : .local, of: device)
            await device.startAgain()
            // Chats are moved before models are.
            let model = target == .local ? nil : ModelManager.shared.newCloudModel(profile: CloudModel(deviceId: Storage.deviceId)).id
            let moment = try #require(try await Self.moments(of: device, turning: target).first {
                $0.isSyncOn && $0.opened != target && $0.copied == 2
            })
            let own = F.newId()
            try F.package(id: own, entries: ["Of B"], root: device.containerB.appendingPathComponent("FlowDown/Conversations", isDirectory: true))
            try await Self.start(device, from: moment) {
                device.account.withLock { $0 = .init(container: device.containerB, token: DataAreaSandbox.tokenB) }
            }
            try #require(FDConvDataArea.activeArea?.kind == .iCloud && Self.shown == [own])
            let left = Self.ids(in: .local, of: device)
            try #require(left.count == 2)

            let title = "Changed without sync"
            let ofA = chats + ["Chat ", "attached to ", title] + [model].compactMap(\.self)
            Self.expectNothing(of: ofA, in: device.containerB)
            for _ in 0 ..< 2 {
                #expect(try await Self.notice(turningSync: false, on: device) == nil)
                #expect(Self.shown == (left + [own]).sorted())
                #expect(model == nil || ModelManager.shared.cloudModel(identifier: model) != nil)
                ConversationManager.shared.editConversation(identifier: left[0]) { $0.update(\.title, to: title) }
                await device.settle()

                #expect(try await Self.notice(turningSync: true, on: device) == [
                    "Some Items Belong to Another Apple Account",
                    "They are from the Apple Account you used before and were not moved to iCloud for the current account. They are still on this device. To see them again, sign in to that account or turn off iCloud Sync.",
                ])
                #expect(Self.shown == [own])
                #expect(Self.ids(in: .local, of: device) == left)
                Self.expectNothing(of: ofA, in: device.containerB)
            }

            // While the app is open, and while it is closed.
            if target == .local {
                _ = try await device.changeAccount(container: device.sandbox.container, token: DataAreaSandbox.tokenA)
            } else {
                await device.startAgain { device.account.withLock { $0 = .init(container: device.sandbox.container, token: DataAreaSandbox.tokenA) } }
            }
            try await Self.expectNothingLeft(device)
            #expect(Self.shown == chats)
            #expect(Self.ids(in: .iCloud, of: device) == chats)
            #expect(ConversationManager.shared.conversations.value.values.filter { $0.title == title }.map { $0.id.lowercased() } == [left[0]])
            if let model {
                let area = try #require(FDConvDataArea.activeArea)
                #expect(ModelManager.shared.cloudModel(identifier: model) != nil)
                #expect(device.modelFiles(in: area).count == 1)
            }
            Self.expectNothing(of: ofA, in: device.containerB)
            #expect(FDConvStore.packages(root: device.containerB.appendingPathComponent("FlowDown/Conversations", isDirectory: true)).count == 1)
        }
    }

    /// Turns sync on or off and returns what is said after it.
    @MainActor
    private static func notice(turningSync enabled: Bool, on device: SyncedDevice) async throws -> [String]? {
        let outcome = try await DataAreaSwitchCoordinator.shared.setSyncEnabled(enabled)
        await device.settle()
        let area = try #require(FDConvDataArea.activeArea)
        device.sandbox.track(area)
        try #require(area.kind == (enabled ? .iCloud : .local))
        return outcome.notice.map { [String(localized: $0.title), String(localized: $0.message)] }
    }

    /// None of `texts` is in the path or in the contents of a file of `container`.
    private static func expectNothing(of texts: [String], in container: URL, sourceLocation: SourceLocation = #_sourceLocation) {
        let files = DataAreaSandbox.snapshot(of: container)
        #expect(!files.isEmpty, sourceLocation: sourceLocation)
        for (path, data) in files {
            let content = "\(path)\n\(String(decoding: data, as: UTF8.self))"
            #expect(texts.filter { content.localizedCaseInsensitiveContains($0) } == [], "\(path)", sourceLocation: sourceLocation)
        }
    }

    // MARK: Closing The App

    /// A view of the suite before can open its conversation once more, 100 ms after that was deleted. It would be made anew in the
    /// data of this device, and counted.
    @MainActor
    private static func onDevice(
        _ label: String, oldDatabase: ((SQLiteTestSeeder) throws -> Void)? = nil, _ body: (SyncedDevice) async throws -> Void,
    ) async throws {
        try await Task.sleep(for: .milliseconds(500))
        try await SyncedDevice.with(label, oldDatabase: oldDatabase, body)
    }

    /// The app's files and the stored choice at one moment of a switch: what is left when the app is closed then.
    private struct Moment: CustomStringConvertible {
        var number: Int
        var folder: URL
        var isSyncOn: Bool
        /// What `state.json` names.
        var opened: DataAreaKind?
        /// How many conversations are on this device.
        var copied: Int
        var error: String?

        var description: String { "closed at moment \(number), sync \(isSyncOn ? "on" : "off"), \(opened?.rawValue ?? "nothing") open, \(copied) on this device" }
    }

    /// Keeps a `Moment` whenever it is asked, until `target` is the data area in use.
    private final class Recorder: Sendable {
        private let directories: LocalDirectories
        private let container: URL
        private let folder: URL
        private let target: DataAreaKind
        private let taken = OSAllocatedUnfairLock<[Moment]>(initialState: [])

        init(_ sandbox: DataAreaSandbox, target: DataAreaKind) {
            directories = sandbox.directories
            container = sandbox.container
            folder = sandbox.folder
            self.target = target
        }

        var moments: [Moment] { taken.withLock { $0 } }

        func note() {
            taken.withLock { taken in
                guard taken.last?.opened != target else { return }
                let conversations = directories.localData.appendingPathComponent("Conversations", isDirectory: true)
                var moment = Moment(
                    number: taken.count + 1, folder: folder.appendingPathComponent("moment-\(taken.count + 1)", isDirectory: true),
                    isSyncOn: SyncSettings.isSyncEnabled, opened: DataAreaState.read(directories.state)?.kind,
                    copied: FDConvStore.packages(root: conversations).count,
                )
                do {
                    let manager = FileManager.default
                    try manager.createDirectory(at: moment.folder, withIntermediateDirectories: true)
                    try manager.copyItem(at: directories.applicationSupport, to: moment.folder.appendingPathComponent("appSupport", isDirectory: true))
                    try manager.copyItem(at: container, to: moment.folder.appendingPathComponent("container", isDirectory: true))
                } catch {
                    moment.error = "\(error)"
                }
                taken.append(moment)
            }
        }
    }

    /// Switches sync, and returns a moment for every conversation read or written meanwhile, one right after the choice was stored,
    /// and one right after `state.json` was.
    @MainActor
    private static func moments(of device: SyncedDevice, turning target: DataAreaKind) async throws -> [Moment] {
        let recorder = Recorder(device.sandbox, target: target)
        let container = FDConvDataArea.fileProviderContainerURLProvider
        defer {
            DataAreaFiles.accessProbe = nil
            FDConvDataArea.versionProviderFactory = { FakeVersionProvider() }
            FDConvDataArea.fileProviderContainerURLProvider = container
        }
        DataAreaFiles.accessProbe = { if $0.pathExtension == "fdconv" { recorder.note() } }
        // A data area is about to be made.
        FDConvDataArea.versionProviderFactory = {
            recorder.note()
            return FakeVersionProvider()
        }
        // It is open, and `state.json` says so.
        FDConvDataArea.fileProviderContainerURLProvider = {
            recorder.note()
            return nil
        }
        let area = try await device.setSync(target == .iCloud)
        try #require(area.kind == target)
        var moments = recorder.moments
        // What was deleted is noted, and the choice is not stored yet.
        if target == .local, let index = moments.firstIndex(where: { !$0.isSyncOn }) {
            var before = moments[index]
            before.isSyncOn = true
            moments.insert(before, at: index)
        }
        for moment in moments { print(moment) }
        try #require(moments.compactMap(\.error) == [])
        try #require(moments.contains { $0.isSyncOn == (target == .iCloud) && $0.opened != target }, "after the choice was stored")
        try #require(moments.last?.opened == target)
        return moments
    }

    /// The app is closed at `moment` and started again.
    @MainActor
    private static func start(_ device: SyncedDevice, from moment: Moment, whileClosed: () throws -> Void = {}) async throws {
        var failure: Error?
        await device.startAgain {
            do {
                let places = [("appSupport", device.sandbox.directories.applicationSupport), ("container", device.sandbox.container)]
                for (name, place) in places {
                    try FileManager.default.removeItem(at: place)
                    try FileManager.default.copyItem(at: moment.folder.appendingPathComponent(name, isDirectory: true), to: place)
                }
                SyncSettings.setSyncEnabled(moment.isSyncOn)
                try whileClosed()
            } catch {
                failure = error
            }
        }
        if let failure { throw failure }
        await device.settle()
    }

    /// Four conversations in iCloud, and what is left whenever the app is closed while sync is turned off.
    @MainActor
    private static func turnOff(_ device: SyncedDevice) async throws -> (chats: [String], moments: [Moment]) {
        let chats = try makeChats(4, in: .iCloud, of: device)
        await device.startAgain()
        try #require(shown == chats)
        let moments = try await Self.moments(of: device, turning: .local)
        try #require(shown == chats)
        return (chats, moments)
    }

    private static func halfway(_ moments: [Moment]) throws -> Moment {
        try #require(moments.first { $0.copied == 2 && $0.opened == .iCloud })
    }

    /// Everything is copied, and the choice is not stored yet.
    private static func copied(_ moments: [Moment]) throws -> Moment {
        try #require(moments.last { $0.isSyncOn && $0.opened == .iCloud })
    }

    // MARK: What Is There

    /// Once the app has moved back what a copy left on this device.
    @MainActor
    private static func expectNothingLeft(_ device: SyncedDevice, _ comment: String = "", sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try? await ConvTest.waitUntil(timeout: .seconds(15)) { !hasRecord(device) }
        await DataAreaSwitchCoordinator.shared.runSerializedOperation {}
        await device.settle()
        #expect(!hasRecord(device), "\(comment)", sourceLocation: sourceLocation)
        #expect(FDConvStore.packageItems(root: conversations(of: device, .local)).map(\.name) == [], "\(comment)", sourceLocation: sourceLocation)
    }

    @MainActor
    private static func makeChats(_ count: Int, in kind: DataAreaKind, of device: SyncedDevice) throws -> [String] {
        try (0 ..< count).map { number in
            let id = F.newId()
            try F.package(
                id: id, entries: ["Chat \(number)"], attachments: ["note.txt": Data("attached to \(number)".utf8)],
                root: conversations(of: device, kind), creationMs: F.creationMs + Int64(number) * 60000,
            )
            return id
        }.sorted()
    }

    @MainActor
    private static var shown: [String] { ConversationManager.shared.conversations.value.keys.map { $0.lowercased() }.sorted() }

    @MainActor
    private static func conversations(of device: SyncedDevice, _ kind: DataAreaKind) -> URL {
        let root = kind == .local ? device.sandbox.directories.localData : device.sandbox.container.appendingPathComponent("FlowDown", isDirectory: true)
        return root.appendingPathComponent("Conversations", isDirectory: true)
    }

    @MainActor
    private static func ids(in kind: DataAreaKind, of device: SyncedDevice) -> [String] {
        FDConvStore.packages(root: conversations(of: device, kind)).map { FDConvStore.conversationId(ofPackage: $0) ?? $0.lastPathComponent }.sorted()
    }

    @MainActor
    private static func path(of url: URL, in device: SyncedDevice) -> String {
        DataAreaScan.relativePath(of: url, in: device.sandbox.directories.applicationSupport)
    }

    @MainActor
    private static func hasRecord(_ device: SyncedDevice) -> Bool { F.exists(record(of: device)) }

    @MainActor
    private static func record(of device: SyncedDevice) -> URL { ICloudMoveStore.fileURL(in: device.sandbox.directories.local) }
}
