import Combine
@preconcurrency @testable import FlowDown
import Foundation
import OrderedCollections
import os
@testable import Storage
import Testing
import UIKit

/// iCloud Sync on and off, signing in, and "Erase All Data". The ones named `control, …` run the same steps without the trigger.
@Suite(.serialized, .globalAppState)
struct SyncSwitchLossTests {
    typealias F = DataAreaFixtures
    typealias Sandbox = DataAreaSandbox

    // MARK: Erase All Data With Sync Off, Then Sync On

    @Test @MainActor
    func `erasing this device with sync off, then turning sync on, brings the iCloud data back`() async throws {
        let result = try await Self.syncOffThenOn("erase", erases: true)
        #expect(result.iCloudAfter == result.iCloudBefore, "in iCloud after turning sync on: \(result.iCloudAfter)")
        #expect(result.newMarkers == [], "deletion markers that reached iCloud: \(result.newMarkers)")
        #expect(result.inApp == result.iCloudBefore, "in the app after turning sync on: \(result.inApp)")
    }

    @Test @MainActor
    func `control, turning sync off and on without erasing keeps the iCloud data`() async throws {
        let result = try await Self.syncOffThenOn("erase-control", erases: false)
        #expect(result.iCloudAfter == result.iCloudBefore, "in iCloud after turning sync on: \(result.iCloudAfter)")
        #expect(result.newMarkers == [])
        #expect(result.inApp == result.iCloudBefore, "in the app after turning sync on: \(result.inApp)")
    }

    @Test @MainActor
    func `a chat deleted by itself with sync off goes from iCloud, and erasing afterwards keeps the other one there`() async throws {
        let result = try await Self.syncOffThenOn("erase-single", deletesFirstChat: true, erases: true)
        let expected = result.iCloudBefore.filter { $0 != "chat: Kyoto trip" }
        #expect(!result.iCloudAfter.contains("chat: Kyoto trip"), "the one deleted by hand is deleted in iCloud too")
        #expect(result.iCloudAfter == expected, "in iCloud after turning sync on: \(result.iCloudAfter)")
    }

    private struct RoundTrip {
        var iCloudBefore: [String] = []
        var iCloudAfter: [String] = []
        var newMarkers: [String] = []
        var inApp: [String] = []
    }

    /// Sync on with 2 chats, 1 model, 1 server, 1 template; sync off; (one chat deleted); (Erase All Data); sync on.
    @MainActor
    private static func syncOffThenOn(_ label: String, deletesFirstChat: Bool = false, erases: Bool) async throws -> RoundTrip {
        var result = RoundTrip()
        try await withPhone(label) { phone in
            let sandbox = phone.sandbox
            let iCloudRoot = sandbox.container.appendingPathComponent("FlowDown", isDirectory: true)
            phone.signedIn.withLock { $0 = true }
            SyncSettings.setSyncEnabled(true)
            phone.install(on: sandbox)
            await phone.launch()
            try #require(FDConvDataArea.activeArea?.kind == .iCloud)

            let kyoto = await phone.makeChat("Kyoto trip", saying: ["Where to stay?", "Near the station."])
            let bread = await phone.makeChat("Bread recipe", saying: ["How much water?", "350 g."])
            let model = CloudModel(
                deviceId: "dev", model_identifier: "audit/m1", endpoint: "https://audit.invalid/v1/chat/completions", token: "audit-token", name: "My Model",
            )
            ModelManager.shared.insertCloudModel(model)
            let server = MCPService.shared.create {
                $0.update(\.name, to: "My Server")
                $0.update(\.endpoint, to: "https://audit-mcp.invalid/mcp")
            }
            let template = ChatTemplate(id: UUID(), name: "My Template", avatar: Data([1]), prompt: "Be brief", inheritApplicationPrompt: true)
            ChatTemplateManager.shared.addTemplate(template)
            await phone.settle()
            let labels = [
                kyoto.lowercased(): "chat: Kyoto trip", bread.lowercased(): "chat: Bread recipe", model.id.lowercased(): "model: My Model",
                server.id.lowercased(): "server: My Server", template.id.uuidString.lowercased(): "template: My Template",
            ]
            result.iCloudBefore = contents(of: iCloudRoot, labels: labels)
            try #require(result.iCloudBefore == labels.values.sorted(), "set up in iCloud: \(result.iCloudBefore)")
            try #require(markers(in: iCloudRoot, labels: labels) == [])

            let turnedOff = try await DataAreaSwitchCoordinator.shared.setSyncEnabled(false)
            guard case let .switched(localArea, _) = turnedOff, localArea.kind == .local else {
                Issue.record("sync was not turned off: \(turnedOff)")
                return
            }
            sandbox.track(localArea)
            await phone.settle()
            try #require(contents(of: localArea.rootURL, labels: labels) == result.iCloudBefore, "turning sync off copied everything to this device")
            let iCloudWhileOff = Sandbox.snapshot(of: iCloudRoot)

            if deletesFirstChat {
                ConversationManager.shared.deleteConversation(identifier: kyoto)
                await phone.settle()
            }
            if erases {
                try await DataMaintenance.eraseAllData()
                await phone.settle()
                try #require(contents(of: localArea.rootURL, labels: labels) == [], "this device is empty after the erase")
            }
            #expect(Sandbox.snapshot(of: iCloudRoot) == iCloudWhileOff, "with sync off nothing changes in iCloud")

            let turnedOn = try await DataAreaSwitchCoordinator.shared.setSyncEnabled(true)
            guard case let .switched(iCloudArea, _) = turnedOn, iCloudArea.kind == .iCloud else {
                Issue.record("sync was not turned on: \(turnedOn)")
                return
            }
            sandbox.track(iCloudArea)
            await phone.settle()
            result.iCloudAfter = contents(of: iCloudRoot, labels: labels)
            result.newMarkers = markers(in: iCloudRoot, labels: labels)
            var inApp = ConversationManager.shared.conversations.value.keys.compactMap { labels[$0.lowercased()] }
            inApp += [ModelManager.shared.cloudModel(identifier: model.id)?.name].compactMap(\.self).map { "model: \($0)" }
            inApp += [MCPService.shared.server(with: server.id)?.name].compactMap(\.self).map { "server: \($0)" }
            inApp += [ChatTemplateManager.shared.template(for: template.id)?.name].compactMap(\.self).map { "template: \($0)" }
            result.inApp = inApp.sorted()
            print("\(label): iCloud before \(result.iCloudBefore), after \(result.iCloudAfter), markers \(result.newMarkers), in the app \(result.inApp), status \(DataAreaSyncStatusMonitor.shared.status.value)")
        }
        return result
    }

    // MARK: Signing In (Case A)

    @Test @MainActor
    func `a chat written while signed out is there after signing in with the app closed`() async throws {
        let result = try await Self.signIn("sign-in-closed", appIsClosed: true)
        #expect(result.inApp == ["Written while signed out"], "in the app after signing in: \(result.inApp)")
        #expect(result.inICloud == ["chat: Written while signed out", "template: Made while signed out"], "in iCloud after signing in: \(result.inICloud)")
        #expect(result.leftOnDevice.isEmpty || result.status != .synced, "the status says \(result.status) while only this device has \(result.leftOnDevice)")
    }

    @Test @MainActor
    func `control, a chat written while signed out is there after signing in with the app open`() async throws {
        let result = try await Self.signIn("sign-in-open", appIsClosed: false)
        #expect(result.inApp == ["Written while signed out"], "in the app after signing in: \(result.inApp)")
        #expect(result.inICloud == ["chat: Written while signed out", "template: Made while signed out"], "in iCloud after signing in: \(result.inICloud)")
        #expect(result.leftOnDevice == [])
        #expect(result.status == .synced)
    }

    private struct SignIn {
        var inApp: [String] = []
        var inICloud: [String] = []
        var leftOnDevice: [String] = []
        var status = DataAreaSyncStatus.syncOff
    }

    /// Sync on but signed out: a chat and a template are made; then the person signs in, with the app closed or open.
    @MainActor
    private static func signIn(_ label: String, appIsClosed: Bool) async throws -> SignIn {
        var result = SignIn()
        try await withPhone(label) { phone in
            let sandbox = phone.sandbox
            phone.signedIn.withLock { $0 = false }
            SyncSettings.setSyncEnabled(true)
            phone.install(on: sandbox)
            await phone.launch()
            try #require(FDConvDataArea.activeArea?.kind == .local)
            try #require(await DataAreaSyncStatusMonitor.shared.refreshNow() == .notSignedIn)
            let chat = await phone.makeChat("Written while signed out", saying: ["Question", "Answer"])
            let template = ChatTemplate(id: UUID(), name: "Made while signed out", avatar: Data([1]), prompt: "Be brief", inheritApplicationPrompt: true)
            ChatTemplateManager.shared.addTemplate(template)
            await phone.settle()
            let labels = [chat.lowercased(): "chat: Written while signed out", template.id.uuidString.lowercased(): "template: Made while signed out"]
            try #require(contents(of: sandbox.directories.localData, labels: labels) == labels.values.sorted())

            if appIsClosed {
                await phone.quit()
                phone.signedIn.withLock { $0 = true }
                phone.install(on: sandbox)
                await phone.launch()
            } else {
                phone.signedIn.withLock { $0 = true }
            }
            // What `.NSUbiquityIdentityDidChange` and returning to the foreground run.
            await DataAreaSwitchCoordinator.shared.handleAccountIdentityChange()
            let area = try #require(FDConvDataArea.activeArea)
            sandbox.track(area)
            try #require(area.kind == .iCloud, "iCloud is open after signing in")
            // Time for anything late.
            try? await ConvTest.waitUntil(timeout: .seconds(5)) { ConversationManager.shared.conversations.value[chat] != nil }
            await phone.settle()
            result.inApp = ConversationManager.shared.conversations.value.values.map(\.title).sorted()
            result.inICloud = contents(of: area.rootURL, labels: labels)
            result.leftOnDevice = contents(of: sandbox.directories.localData, labels: labels)
            result.status = await DataAreaSyncStatusMonitor.shared.refreshNow()
            print("\(label): in the app \(result.inApp), in iCloud \(result.inICloud), only in LocalData \(result.leftOnDevice), status \(result.status)")
        }
        return result
    }

    // MARK: The iCloud Copy Is Not Downloaded (Case B)

    @Test @MainActor
    func `a reply written while sync was off is there once the iCloud copy is downloaded`() async throws {
        let result = try await Self.turnSyncOn("placeholder", iCloudCopyIsDownloaded: false)
        #expect(result.inApp == result.written, "shown in the chat: \(result.inApp)")
        #expect(result.inICloud == result.written, "in the iCloud file: \(result.inICloud)")
        #expect(result.leftOnDevice.isEmpty || result.status != .synced, "the status says \(result.status) while LocalData still has \(result.leftOnDevice)")
    }

    @Test @MainActor
    func `control, a reply written while sync was off is there when the iCloud copy was downloaded already`() async throws {
        let result = try await Self.turnSyncOn("downloaded", iCloudCopyIsDownloaded: true)
        #expect(result.inApp == result.written, "shown in the chat: \(result.inApp)")
        #expect(result.inICloud == result.written, "in the iCloud file: \(result.inICloud)")
        #expect(result.leftOnDevice == [])
    }

    private struct TurnedOn {
        var written: [String] = []
        var inApp: [String] = []
        var inICloud: [String] = []
        var leftOnDevice: [String] = []
        var status = DataAreaSyncStatus.syncOff
    }

    /// iCloud has a chat as it was before sync was turned off; this device's copy has two messages more. Sync is turned on
    /// while the iCloud copy is a placeholder (or downloaded), then the download arrives.
    @MainActor
    private static func turnSyncOn(_ label: String, iCloudCopyIsDownloaded: Bool) async throws -> TurnedOn {
        var result = TurnedOn()
        try await withPhone(label) { phone in
            let sandbox = phone.sandbox
            let iCloudConversations = sandbox.container.appendingPathComponent("FlowDown/Conversations", isDirectory: true)
            let localConversations = sandbox.directories.localData.appendingPathComponent("Conversations", isDirectory: true)
            let id = F.newId()
            let before = try chatFile(id: id, title: "Shared chat", messages: ["Question", "Answer"])
            let now = try appending(["Asked with sync off", "Answered with sync off"], to: before)
            result.written = messages(in: now)
            try #require(result.written == ["Question", "Answer", "Asked with sync off", "Answered with sync off"])
            let localPackage = ConversationPackage.packageURL(root: localConversations, conversationId: id, creationMilliseconds: F.creationMs)
            let iCloudPackage = ConversationPackage.packageURL(root: iCloudConversations, conversationId: id, creationMilliseconds: F.creationMs)
            try ConversationPackage.write(jsonl: now, attachments: [:], to: localPackage)

            phone.signedIn.withLock { $0 = true }
            SyncSettings.setSyncEnabled(false)
            phone.install(on: sandbox)
            await phone.launch()
            try #require(FDConvDataArea.activeArea?.kind == .local)
            try #require(ConversationManager.shared.conversations.value[id]?.title == "Shared chat")

            var placeholder: URL?
            if iCloudCopyIsDownloaded {
                try ConversationPackage.write(jsonl: before, attachments: [:], to: iCloudPackage)
            } else {
                placeholder = try F.placeholder(for: iCloudPackage)
            }
            let turnedOn = try await DataAreaSwitchCoordinator.shared.setSyncEnabled(true)
            guard case let .switched(area, report) = turnedOn, area.kind == .iCloud else {
                Issue.record("sync was not turned on: \(turnedOn)")
                return
            }
            sandbox.track(area)
            try #require(report.failedItems == [])
            try #require(report.waitingForDownload.count == (iCloudCopyIsDownloaded ? 0 : 1), "waiting: \(report.waitingForDownload)")

            // The download arrives.
            if let placeholder {
                try FileManager.default.removeItem(at: placeholder)
                try ConversationPackage.write(jsonl: before, attachments: [:], to: iCloudPackage)
            }
            let reconciler = try #require(ConversationManager.shared.files.activeReconciler)
            _ = try await ConvTest.runOffMain { reconciler.reconcileNow() }
            try await ConvTest.waitUntil(timeout: .seconds(15)) {
                ConversationManager.shared.conversations.value[id] != nil && !ConversationManager.shared.isConversationDownloading(id)
            }
            // The app comes to the foreground, and the person turns the switch on once more.
            await DataAreaSwitchCoordinator.shared.handleAccountIdentityChange()
            _ = try await DataAreaSwitchCoordinator.shared.setSyncEnabled(true)
            let jsonl = ConversationPackage.jsonlURL(package: iCloudPackage)
            let written = result.written
            try? await ConvTest.waitUntil(timeout: .seconds(5)) { (try? Data(contentsOf: jsonl)).map(messages(in:)) == written }
            await phone.settle()

            result.inICloud = try messages(in: Data(contentsOf: jsonl))
            let session = ConversationSessionManager.shared.session(for: id)
            await session.waitUntilOpen()
            result.inApp = session.messages.filter { $0.role == .user || $0.role == .assistant }.map(\.document)
            if let left = try? Data(contentsOf: ConversationPackage.jsonlURL(package: localPackage)) {
                let inICloud = result.inICloud
                result.leftOnDevice = messages(in: left).filter { !inICloud.contains($0) }
            }
            result.status = await DataAreaSyncStatusMonitor.shared.refreshNow()
            print("\(label): in the app \(result.inApp), in iCloud \(result.inICloud), only in LocalData \(result.leftOnDevice), status \(result.status)")
        }
        return result
    }

    // MARK: Killed While Sync Is Being Turned On (Case C)

    @Test @MainActor
    func `every chat is there after the app was killed while sync was being turned on`() async throws {
        let result = try await Self.killWhileTurningSyncOn("killed", midway: true)
        #expect(result.inApp == ["First chat", "Second chat"], "in the app after the next launch: \(result.inApp)")
        #expect(result.inICloud == ["chat: First chat", "chat: Second chat"], "in iCloud after the next launch: \(result.inICloud)")
        #expect(result.leftOnDevice.isEmpty || result.status != .synced, "the status says \(result.status) while only this device has \(result.leftOnDevice)")
    }

    @Test @MainActor
    func `control, every chat is there after the app was closed once sync had been turned on`() async throws {
        let result = try await Self.killWhileTurningSyncOn("not-killed", midway: false)
        #expect(result.inApp == ["First chat", "Second chat"], "in the app after the next launch: \(result.inApp)")
        #expect(result.inICloud == ["chat: First chat", "chat: Second chat"], "in iCloud after the next launch: \(result.inICloud)")
        #expect(result.leftOnDevice == [])
    }

    /// The disk as it is when the first of two chats has been moved to iCloud and the second has not (a kill leaves just
    /// that): copied to a second sandbox from inside the real switch, together with the saved sync setting.
    private final class DiskAtTheKill: @unchecked Sendable {
        private let lock = NSLock()
        private let source: Sandbox
        private let target: Sandbox
        private let isMoment: (@Sendable () -> Bool)?
        private var syncSetting: Bool?
        private var failure: Error?

        /// `isMoment` names another moment.
        init(source: Sandbox, target: Sandbox, isMoment: (@Sendable () -> Bool)? = nil) {
            self.source = source
            self.target = target
            self.isMoment = isMoment
        }

        /// The sync setting saved at that moment; nil when the moment never came.
        var savedSyncSetting: Bool? { lock.withLock { syncSetting } }
        var error: Error? { lock.withLock { failure } }

        func look() {
            lock.withLock {
                guard syncSetting == nil else { return }
                let moved = FDConvStore.packageItems(root: source.container.appendingPathComponent("FlowDown/Conversations", isDirectory: true))
                let left = FDConvStore.packageItems(root: source.directories.localData.appendingPathComponent("Conversations", isDirectory: true))
                guard isMoment?() ?? (moved.count == 1 && left.count == 1) else { return }
                syncSetting = SyncSettings.isSyncEnabled
                do {
                    let manager = FileManager.default
                    for (from, to) in [(source.directories.applicationSupport, target.directories.applicationSupport), (source.container, target.container)] {
                        try manager.removeItem(at: to)
                        try manager.copyItem(at: from, to: to)
                    }
                } catch {
                    failure = error
                }
            }
        }
    }

    @MainActor
    private static func killWhileTurningSyncOn(_ label: String, midway: Bool) async throws -> SignIn {
        var result = SignIn()
        try await withPhone(label) { phone in
            let sandbox = phone.sandbox
            let killed = try Sandbox("\(label)-disk")
            defer { killed.finish() }
            phone.signedIn.withLock { $0 = true }
            SyncSettings.setSyncEnabled(false)
            phone.install(on: sandbox)
            await phone.launch()
            try #require(FDConvDataArea.activeArea?.kind == .local)
            let first = await phone.makeChat("First chat", saying: ["Question 1", "Answer 1"])
            let second = await phone.makeChat("Second chat", saying: ["Question 2", "Answer 2"])
            await phone.settle()
            let labels = [first.lowercased(): "chat: First chat", second.lowercased(): "chat: Second chat"]
            try #require(contents(of: sandbox.directories.localData, labels: labels) == labels.values.sorted())

            let disk = DiskAtTheKill(source: sandbox, target: killed)
            if midway { DataAreaFiles.accessProbe = { _ in disk.look() } }
            let turnedOn = try await DataAreaSwitchCoordinator.shared.setSyncEnabled(true)
            DataAreaFiles.accessProbe = nil
            guard case let .switched(area, report) = turnedOn, area.kind == .iCloud else {
                Issue.record("sync was not turned on: \(turnedOn)")
                return
            }
            sandbox.track(area)
            try #require(report.conversationsCopied == 2 && report.failedItems == [])
            await phone.quit()

            let next = midway ? killed : sandbox
            if midway {
                if let error = disk.error { throw error }
                try #require(disk.savedSyncSetting == true, "the setting is saved as on before the chats are moved: \(String(describing: disk.savedSyncSetting))")
                try #require(contents(of: killed.container.appendingPathComponent("FlowDown", isDirectory: true), labels: labels).count == 1)
                try #require(contents(of: killed.directories.localData, labels: labels).count == 1)
            }
            // The next launch, on the disk the kill left.
            phone.install(on: next)
            await phone.launch()
            await DataAreaSwitchCoordinator.shared.handleAccountIdentityChange()
            let opened = try #require(FDConvDataArea.activeArea)
            next.track(opened)
            try #require(opened.kind == .iCloud)
            try? await ConvTest.waitUntil(timeout: .seconds(5)) { ConversationManager.shared.conversations.value.count == 2 }
            await phone.settle()
            result.inApp = ConversationManager.shared.conversations.value.values.map(\.title).sorted()
            result.inICloud = contents(of: opened.rootURL, labels: labels)
            result.leftOnDevice = contents(of: next.directories.localData, labels: labels)
            result.status = await DataAreaSyncStatusMonitor.shared.refreshNow()
            print("\(label): in the app \(result.inApp), in iCloud \(result.inICloud), only in LocalData \(result.leftOnDevice), status \(result.status)")
            // Closed before its folder goes (`finish`).
            await phone.quit()
        }
        return result
    }

    // MARK: While Something Waits For iCloud

    @Test @MainActor
    func `what waits for one iCloud account does not go into the iCloud of another one`() async throws {
        try await Self.withWaitingChat("waits-other-account") { phone, chat in
            let sandbox = phone.sandbox
            // Signed out, where the chat is used on this device and another one is written.
            phone.signedIn.withLock { $0 = false }
            await DataAreaSwitchCoordinator.shared.handleAccountIdentityChange()
            try #require(FDConvDataArea.activeArea?.kind == .local)
            let new = await phone.makeChat("Written while signed out", saying: ["Question", "Answer"])

            let otherContainer = sandbox.folder.appendingPathComponent("OtherContainer", isDirectory: true)
            try FileManager.default.createDirectory(at: otherContainer, withIntermediateDirectories: true)
            phone.otherContainer.withLock { $0 = otherContainer }
            phone.signedIn.withLock { $0 = true }
            await DataAreaSwitchCoordinator.shared.handleAccountIdentityChange()
            let other = try #require(FDConvDataArea.activeArea)
            sandbox.track(other)
            try #require(other.kind == .iCloud && other.rootURL.path.hasPrefix(otherContainer.path))
            await phone.settle()
            let labels = [chat.id.lowercased(): "waiting", new.lowercased(): "new"]
            #expect(Self.contents(of: other.rootURL, labels: labels) == ["new"])
            #expect(try Self.messages(in: Data(contentsOf: ConversationPackage.jsonlURL(package: chat.localPackage))) == chat.written)

            // Back in the first account, where the download arrived.
            try chat.arrive()
            phone.otherContainer.withLock { $0 = nil }
            await DataAreaSwitchCoordinator.shared.handleAccountIdentityChange()
            await phone.settle()
            #expect(try Self.messages(in: Data(contentsOf: ConversationPackage.jsonlURL(package: chat.iCloudPackage))) == chat.written)
            #expect(!FileManager.default.fileExists(atPath: chat.record.path), "nothing waits any more")
            #expect(await DataAreaSyncStatusMonitor.shared.refreshNow() == .synced)
        }
    }

    @Test @MainActor
    func `the status names what waits for iCloud`() async throws {
        try await Self.withWaitingChat("waits-status") { _, chat in
            #expect(await DataAreaSyncStatusMonitor.shared.refreshNow() != .synced)
            #expect(DataAreaSyncStatusMonitor.shared.transfer.value.uploadingConversations == 1)
            // Only the upload is left to say once the download is there.
            try chat.arrive()
            let reconciler = try #require(ConversationManager.shared.files.activeReconciler)
            _ = try await ConvTest.runOffMain { reconciler.reconcileNow() }
            // Nothing but the arrival makes it go on.
            try await ConvTest.waitUntil(timeout: .seconds(15)) { DataAreaSyncStatusMonitor.shared.status.value == .synced }
            #expect(try Self.messages(in: Data(contentsOf: ConversationPackage.jsonlURL(package: chat.iCloudPackage))) == chat.written)
            #expect(DataAreaSyncStatusMonitor.shared.transfer.value.uploadingConversations == 0)
        }
    }

    @Test @MainActor
    func `what waited for iCloud does not come back after everything was erased`() async throws {
        try await Self.withWaitingChat("waits-erased") { phone, chat in
            try await DataMaintenance.eraseAllData()
            await phone.settle()
            #expect(!FileManager.default.fileExists(atPath: chat.localPackage.path))
            #expect(!FileManager.default.fileExists(atPath: chat.record.path))
            await phone.quit()
            phone.install(on: phone.sandbox)
            await phone.launch()
            await DataAreaSwitchCoordinator.shared.handleAccountIdentityChange()
            await phone.settle()
            #expect(!FileManager.default.fileExists(atPath: ConversationPackage.jsonlURL(package: chat.iCloudPackage).path))
            #expect(ConversationManager.shared.conversations.value[chat.id] == nil)
        }
    }

    @Test @MainActor
    func `what waited for iCloud does not come back when the app was closed while everything was being erased`() async throws {
        try await Self.withWaitingChat("waits-erase-killed") { phone, chat in
            let sandbox = phone.sandbox
            let killed = try Sandbox("waits-erase-killed-disk")
            defer { killed.finish() }
            // Only on this device: its turn had not come when sync was turned on.
            let waitingId = F.newId()
            let local = sandbox.directories.localData.appendingPathComponent("Conversations", isDirectory: true)
            let waiting = ConversationPackage.packageURL(root: local, conversationId: waitingId, creationMilliseconds: F.creationMs)
            try ConversationPackage.write(jsonl: Self.chatFile(id: waitingId, title: "Not moved yet", messages: ["Question", "Answer"]), attachments: [:], to: waiting)
            var record = try #require(try ICloudMoveStore.read(from: chat.record))
            let account = try #require(record.accounts.keys.first)
            let path = try #require(FDConvStore.relativePath(ofPackage: waiting, root: local))
            record.accounts[account]?.items.insert(path)
            try ICloudMoveStore.restore(record, at: chat.record)

            let removedId = await phone.makeChat("In iCloud", saying: ["Question", "Answer"])
            let iCloud = try #require(FDConvDataArea.activeArea).conversationsURL
            let removed = try #require(FDConvStore.packages(root: iCloud).first { FDConvStore.conversationId(ofPackage: $0) == removedId.lowercased() })
            let marker = ConversationDeletion.markerURL(root: iCloud, conversationId: removedId.lowercased())
            let disk = DiskAtTheKill(source: sandbox, target: killed) {
                FileManager.default.fileExists(atPath: marker.path) && FileManager.default.fileExists(atPath: removed.path)
            }
            DataAreaFiles.accessProbe = { url in
                if url.standardizedFileURL.path == removed.standardizedFileURL.path { disk.look() }
            }
            try await DataMaintenance.eraseAllData()
            DataAreaFiles.accessProbe = nil
            if let error = disk.error { throw error }
            try #require(disk.savedSyncSetting == true, "the moment came")
            await phone.quit()

            phone.install(on: killed)
            await phone.launch()
            await DataAreaSwitchCoordinator.shared.handleAccountIdentityChange()
            await phone.settle()
            let opened = try #require(FDConvDataArea.activeArea)
            killed.track(opened)
            let labels = [waitingId.lowercased(): "chat: Not moved yet", removedId.lowercased(): "chat: In iCloud"]
            #expect(!Self.contents(of: opened.rootURL, labels: labels).contains("chat: Not moved yet"), "in iCloud after the next launch")
            #expect(ConversationManager.shared.conversations.value.values.map(\.title).filter { $0 == "Not moved yet" } == [])
            await phone.quit()
        }
    }

    @Test @MainActor
    func `sync is turned on and every chat is there when what is left cannot be recorded`() async throws {
        try await Self.withPhone("turned-on-not-recorded") { phone in
            let sandbox = phone.sandbox
            phone.signedIn.withLock { $0 = true }
            SyncSettings.setSyncEnabled(false)
            phone.install(on: sandbox)
            await phone.launch()
            _ = await phone.makeChat("First chat", saying: ["Question 1", "Answer 1"])
            _ = await phone.makeChat("Second chat", saying: ["Question 2", "Answer 2"])

            // From the first file on it can be read and not be written, as on a full disk.
            let record = ICloudMoveStore.fileURL(in: sandbox.directories.local)
            defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: record.path) }
            DataAreaFiles.accessProbe = { _ in
                guard FileManager.default.fileExists(atPath: record.path) else { return }
                try? FileManager.default.setAttributes([.immutable: true], ofItemAtPath: record.path)
            }
            let turnedOn = try await DataAreaSwitchCoordinator.shared.setSyncEnabled(true)
            DataAreaFiles.accessProbe = nil
            guard case let .switched(area, report) = turnedOn, area.kind == .iCloud else {
                Issue.record("sync was not turned on: \(turnedOn)")
                return
            }
            sandbox.track(area)
            await phone.settle()
            #expect(report.conversationsCopied == 2)
            #expect(SyncSettings.isSyncEnabled)
            #expect(ConversationManager.shared.conversations.value.values.map(\.title).sorted() == ["First chat", "Second chat"])
            #expect(try ICloudMoveStore.read(from: record)?.accounts.values.map(\.items.count) == [2], "as it was before the move")

            // The next time the app comes to the front.
            try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: record.path)
            await DataAreaSwitchCoordinator.shared.handleAccountIdentityChange()
            await phone.settle()
            #expect(!FileManager.default.fileExists(atPath: record.path))
            #expect(await DataAreaSyncStatusMonitor.shared.refreshNow() == .synced)
        }
    }

    @Test @MainActor
    func `a chat whose download arrives while the others are moved is moved right after them`() async throws {
        try await Self.withWaitingChat("arrives-during", arrivesDuringMove: true) { _, chat in
            try await ConvTest.waitUntil(timeout: .seconds(15)) { !FileManager.default.fileExists(atPath: chat.record.path) }
            #expect(!FileManager.default.fileExists(atPath: chat.localPackage.path))
            #expect(try Self.messages(in: Data(contentsOf: ConversationPackage.jsonlURL(package: chat.iCloudPackage))) == chat.written)
        }
    }

    @Test @MainActor
    func `control, a chat that still cannot be moved after its download is not tried over and over`() async throws {
        try await Self.withWaitingChat("keeps-waiting") { phone, chat in
            let iCloud = try #require(FDConvDataArea.activeArea).conversationsURL
            _ = try F.placeholder(for: ConversationDeletion.markerURL(root: iCloud, conversationId: chat.id.lowercased()))

            let tries = OSAllocatedUnfairLock(initialState: 0)
            DataAreaFiles.accessProbe = { url in
                if url.standardizedFileURL.path == chat.localPackage.standardizedFileURL.path { tries.withLock { $0 += 1 } }
            }
            try chat.arrive()
            let reconciler = try #require(ConversationManager.shared.files.activeReconciler)
            _ = try await ConvTest.runOffMain { reconciler.reconcileNow() }
            try await ConvTest.waitUntil(timeout: .seconds(15)) { tries.withLock { $0 } > 0 }
            for _ in 0 ..< 10 {
                await DataAreaSwitchCoordinator.shared.runSerializedOperation {}
                await phone.settle()
            }
            DataAreaFiles.accessProbe = nil
            #expect(tries.withLock { $0 } <= 2)
            #expect(FileManager.default.fileExists(atPath: chat.localPackage.path))
        }
    }

    @Test @MainActor
    func `the sidebar takes a new chat while what is left is moved into iCloud`() async throws {
        try await Self.withWaitingChat("sidebar-in-use") { _, chat in
            let sidebar = ConversationSelectionView()
            sidebar.updateDataSource()
            let isMoving = OSAllocatedUnfairLock(initialState: false)
            let goOn = DispatchSemaphore(value: 0)
            defer { goOn.signal() }
            DataAreaFiles.accessProbe = { url in
                guard url.standardizedFileURL.path == chat.localPackage.standardizedFileURL.path else { return }
                let isFirst = isMoving.withLock { moving in
                    defer { moving = true }
                    return !moving
                }
                if isFirst { _ = goOn.wait(timeout: .now() + 30) }
            }
            try chat.arrive()
            let reconciler = try #require(ConversationManager.shared.files.activeReconciler)
            _ = try await ConvTest.runOffMain { reconciler.reconcileNow() }
            try await ConvTest.waitUntil(timeout: .seconds(15)) { isMoving.withLock { $0 } }

            let manager = ConversationManager.shared
            let added = manager.createNewConversation()
            manager.editConversation(identifier: added.id) { $0.update(\.title, to: "Added meanwhile") }
            sidebar.updateDataSource()
            #expect(DataAreaSwitchCoordinator.shared.isTransitioning, "Files requests, the sync switch and erasing wait")
            #expect(!sidebar.isHoldingRows)
            #expect(sidebar.dataSource.snapshot().itemIdentifiers.contains(added.id))
            #expect(sidebar.listedConversations[added.id]?.title == "Added meanwhile")

            // Nothing is there yet, as after a launch with every chat still to be moved.
            let chats = manager.conversations.value
            ConversationSelectionView.autoCreatesInitialConversationWhenEmpty = true
            manager.conversations.send([:])
            let empty = ConversationSelectionView()
            empty.updateDataSource()
            ConversationSelectionView.autoCreatesInitialConversationWhenEmpty = false
            #expect(manager.conversations.value.isEmpty, "no empty chat is made")
            #expect(empty.loadingIndicator.isAnimating)
            manager.conversations.send(chats)

            goOn.signal()
            try await ConvTest.waitUntil(timeout: .seconds(15)) { !FileManager.default.fileExists(atPath: chat.record.path) }
            DataAreaFiles.accessProbe = nil
        }
    }

    @Test @MainActor
    func `what waited for iCloud is used on this device after the iCloud data was deleted`() async throws {
        try await Self.withWaitingChat("waits-icloud-deleted") { phone, chat in
            try await DataMaintenance.deleteICloudData()
            await phone.settle()
            try #require(FDConvDataArea.activeArea?.kind == .local)
            #expect(ConversationManager.shared.conversations.value[chat.id] != nil, "in the list")
            #expect(try Self.messages(in: Data(contentsOf: ConversationPackage.jsonlURL(package: chat.localPackage))) == chat.written)
            #expect(!FileManager.default.fileExists(atPath: chat.record.path))
        }
    }

    @Test @MainActor
    func `with a damaged record what waited for iCloud stays on this device and is there with sync off`() async throws {
        try await Self.withWaitingChat("waits-damaged") { phone, chat in
            await phone.quit()
            try Data("{ damaged".utf8).write(to: chat.record)
            phone.install(on: phone.sandbox)
            await phone.launch()
            await DataAreaSwitchCoordinator.shared.handleAccountIdentityChange()
            await phone.settle()
            try #require(FDConvDataArea.activeArea?.kind == .iCloud)
            #expect(try Self.messages(in: Data(contentsOf: ConversationPackage.jsonlURL(package: chat.localPackage))) == chat.written)
            #expect(!FileManager.default.fileExists(atPath: chat.record.path), "moved aside")

            _ = try await DataAreaSwitchCoordinator.shared.setSyncEnabled(false)
            await phone.settle()
            #expect(ConversationManager.shared.conversations.value[chat.id] != nil, "in the list")
            #expect(try Self.messages(in: Data(contentsOf: ConversationPackage.jsonlURL(package: chat.localPackage))) == chat.written)
        }
    }

    @Test
    func `iCloud is opened for the first time again when what has to be moved could not be recorded`() throws {
        try Sandbox.with("move-not-recorded") { sandbox in
            let directories = sandbox.directories
            let record = ICloudMoveStore.fileURL(in: directories.local)
            try sandbox.setup(sandbox.environment(iCloud: true, syncEnabled: false))
            let id = F.newId()
            let package = ConversationPackage.packageURL(
                root: directories.localData.appendingPathComponent("Conversations", isDirectory: true), conversationId: id, creationMilliseconds: F.creationMs,
            )
            try ConversationPackage.write(jsonl: Self.chatFile(id: id, title: "Chat", messages: ["Question", "Answer"]), attachments: [:], to: package)

            // Something that cannot be read or replaced is in the way.
            try FileManager.default.createDirectory(at: record.appendingPathComponent("folder", isDirectory: true), withIntermediateDirectories: true)
            func launch() throws -> DataAreaKind {
                let result = try DataAreaSetup.run(
                    environment: sandbox.environment(iCloud: true, syncEnabled: true), directories: directories, versions: FakeVersionProvider(),
                    post: false, recordsMove: true,
                )
                sandbox.track(result.area)
                return result.area.kind
            }
            #expect(try launch() == .iCloud)
            #expect(DataAreaState.read(directories.state)?.kind == .local)

            try FileManager.default.removeItem(at: record)
            #expect(try launch() == .iCloud)
            #expect(DataAreaState.read(directories.state)?.kind == .iCloud)
            let accounts = try #require(try ICloudMoveStore.read(from: record)).accounts
            #expect(accounts.values.map(\.items.count) == [1])
        }
    }

    private struct WaitingChat {
        var id: String
        var localPackage: URL
        var iCloudPackage: URL
        var placeholder: URL
        var record: URL
        var before: Data
        var written: [String]

        /// The download arrives.
        func arrive() throws {
            try FileManager.default.removeItem(at: placeholder)
            try ConversationPackage.write(jsonl: before, attachments: [:], to: iCloudPackage)
        }
    }

    /// Sync was turned on while the iCloud copy of a chat with two messages more on this device is not downloaded.
    /// `arrivesDuringMove`: it arrives when the chats had their turn and the models have not. `whileOff`: before sync is turned on.
    @MainActor
    private static func withWaitingChat(_ label: String, arrivesDuringMove: Bool = false, whileOff: @MainActor (Conversation.ID) async throws -> Void = { _ in }, _ body: @MainActor (Phone, WaitingChat) async throws -> Void) async throws {
        try await withPhone(label) { phone in
            let sandbox = phone.sandbox
            let id = F.newId()
            let before = try chatFile(id: id, title: "Shared chat", messages: ["Question", "Answer"])
            let now = try appending(["Asked with sync off", "Answered with sync off"], to: before)
            let local = sandbox.directories.localData.appendingPathComponent("Conversations", isDirectory: true)
            let iCloud = sandbox.container.appendingPathComponent("FlowDown/Conversations", isDirectory: true)
            let localPackage = ConversationPackage.packageURL(root: local, conversationId: id, creationMilliseconds: F.creationMs)
            let iCloudPackage = ConversationPackage.packageURL(root: iCloud, conversationId: id, creationMilliseconds: F.creationMs)
            try ConversationPackage.write(jsonl: now, attachments: [:], to: localPackage)
            phone.signedIn.withLock { $0 = true }
            SyncSettings.setSyncEnabled(false)
            phone.install(on: sandbox)
            await phone.launch()
            let chat = try WaitingChat(
                id: id, localPackage: localPackage, iCloudPackage: iCloudPackage, placeholder: F.placeholder(for: iCloudPackage),
                record: ICloudMoveStore.fileURL(in: sandbox.directories.local), before: before, written: messages(in: now),
            )
            let hasArrived = OSAllocatedUnfairLock(initialState: false)
            if arrivesDuringMove {
                ModelManager.shared.saveCloudModelInDataArea(OldAppData.model())
                await phone.settle()
                let hadItsTurn = OSAllocatedUnfairLock(initialState: false)
                DataAreaFiles.accessProbe = { url in
                    guard FileManager.default.fileExists(atPath: chat.record.path) else { return }
                    let path = url.standardizedFileURL.path
                    if path == localPackage.standardizedFileURL.path { hadItsTurn.withLock { $0 = true } }
                    guard path.contains("/Models/"), hadItsTurn.withLock({ $0 }), !hasArrived.withLock({ $0 }) else { return }
                    hasArrived.withLock { $0 = (try? chat.arrive()) != nil }
                }
            }
            try await whileOff(id)
            guard case let .switched(area, report) = try await DataAreaSwitchCoordinator.shared.setSyncEnabled(true), area.kind == .iCloud else {
                Issue.record("sync was not turned on")
                return
            }
            DataAreaFiles.accessProbe = nil
            sandbox.track(area)
            await phone.settle()
            try #require(report.waitingForDownload.count == 1)
            try #require(hasArrived.withLock { $0 } == arrivesDuringMove)
            if !arrivesDuringMove { try #require(FileManager.default.fileExists(atPath: chat.record.path)) }
            try await body(phone, chat)
        }
    }

    // MARK: The Open Chat

    @Test(arguments: 0 ..< 3) @MainActor
    func `the open chat shows its messages and goes on after sync is turned on and off, whichever is moved last`(index: Int) async throws {
        try await Self.withPhone("open-\(index)") { phone in
            phone.signedIn.withLock { $0 = true }
            SyncSettings.setSyncEnabled(false)
            phone.install(on: phone.sandbox)
            await phone.launch()
            var ids: [Conversation.ID] = []
            for number in 0 ..< 3 { await ids.append(phone.makeChat("Chat \(number)", saying: ["Question \(number)", "Answer \(number)"])) }
            var written = ["Question \(index)", "Answer \(index)"]
            try await withAsyncWindow { _, controller in
                let screen = Screen(in: controller)
                ChatSelection.shared.select(ids[index])
                try await ConvTest.waitUntil { screen.texts == written }
                for turnsOn in [true, false, true] {
                    let timesShown = screen.timesShown
                    let outcome = try await DataAreaSwitchCoordinator.shared.setSyncEnabled(turnsOn)
                    guard case let .switched(area, _) = outcome, area.kind == (turnsOn ? .iCloud : .local) else {
                        Issue.record("sync was not switched: \(outcome)")
                        return
                    }
                    phone.sandbox.track(area)
                    try await ConvTest.waitUntil { screen.timesShown > timesShown }
                    try await Self.goOn(ids[index], on: screen, after: &written, with: "Sync is \(turnsOn ? "on" : "off")", phone: phone)
                }
            }
        }
    }

    @Test @MainActor
    func `the open chat shows its messages and goes on once its iCloud copy is downloaded`() async throws {
        try await withAsyncWindow { _, controller in
            var screen: Screen?
            try await Self.withWaitingChat("open-waits", whileOff: { id in
                screen = Screen(in: controller)
                ChatSelection.shared.select(id)
                try await ConvTest.waitUntil { screen?.texts.count == 4 }
            }) { phone, chat in
                let screen = try #require(screen)
                defer { screen.close() }
                try chat.arrive()
                let reconciler = try #require(ConversationManager.shared.files.activeReconciler)
                _ = try await ConvTest.runOffMain { reconciler.reconcileNow() }
                try await ConvTest.waitUntil(timeout: .seconds(15)) { !FileManager.default.fileExists(atPath: chat.record.path) }
                var written = chat.written
                try await Self.goOn(chat.id, on: screen, after: &written, with: "It is here", phone: phone)
            }
        }
    }

    @Test @MainActor
    func `a chat opened while sync is being turned on shows its messages and goes on`() async throws {
        try await Self.withPhone("opened-meanwhile") { phone in
            phone.signedIn.withLock { $0 = true }
            SyncSettings.setSyncEnabled(false)
            phone.install(on: phone.sandbox)
            await phone.launch()
            let open = await phone.makeChat("Open", saying: ["Question", "Answer"])
            let other = await phone.makeChat("Other", saying: ["How much water?", "350 g."])
            var written = ["How much water?", "350 g."]
            try await withAsyncWindow { _, controller in
                let screen = Screen(in: controller)
                ChatSelection.shared.select(open)
                try await ConvTest.waitUntil { screen.texts == ["Question", "Answer"] }

                // Held before the first chat is moved.
                let record = ICloudMoveStore.fileURL(in: phone.sandbox.directories.local)
                let isMoving = OSAllocatedUnfairLock(initialState: false)
                let moveOn = DispatchSemaphore(value: 0)
                defer { moveOn.signal() }
                DataAreaFiles.accessProbe = { url in
                    guard url.path.contains("/LocalData/Conversations/"), FileManager.default.fileExists(atPath: record.path) else { return }
                    let isFirst = isMoving.withLock { moving in
                        defer { moving = true }
                        return !moving
                    }
                    if isFirst { _ = moveOn.wait(timeout: .now() + 30) }
                }
                let turningOn = Task { try await DataAreaSwitchCoordinator.shared.setSyncEnabled(true) }
                try await ConvTest.waitUntil(timeout: .seconds(15)) { isMoving.withLock { $0 } }
                ChatSelection.shared.select(other)
                try await ConvTest.waitUntil { screen.chatView.conversationIdentifier == other && screen.texts == written }
                moveOn.signal()
                guard case let .switched(area, _) = try await turningOn.value, area.kind == .iCloud else {
                    Issue.record("sync was not turned on")
                    return
                }
                DataAreaFiles.accessProbe = nil
                phone.sandbox.track(area)
                try await ConvTest.waitUntil { screen.chatView.conversationIdentifier == open }

                ChatSelection.shared.select(other)
                try await ConvTest.waitUntil { screen.chatView.conversationIdentifier == other }
                try await Self.goOn(other, on: screen, after: &written, with: "And salt?", phone: phone)
            }
        }
    }

    /// The selected chat, shown by the calls `MainController` makes. That nothing is selected during the switch comes with
    /// what is selected after it: in the app it may be late, too, and everything else arrives while the chat is still shown.
    @MainActor
    private final class Screen {
        let chatView = ChatView()
        private(set) var timesShown = 0
        private var selection: AnyCancellable?

        init(in controller: UIViewController) {
            chatView.frame = controller.view.bounds
            controller.view.addSubview(chatView)
            selection = ChatSelection.shared.selection.receive(on: DispatchQueue.main).sink { [weak self] selection in
                guard let self, let id = selection.identifier else { return }
                chatView.prepareForReuse()
                chatView.use(conversation: id)
                ConversationSessionManager.shared.session(for: id).updateModels()
                timesShown += 1
            }
        }

        func close() {
            selection = nil
            chatView.prepareForReuse()
            chatView.removeFromSuperview()
        }

        var texts: [String] {
            (chatView.currentMessageListView?.entries ?? []).compactMap { entry in
                switch entry {
                case let .userContent(_, message, _), let .aiContent(_, message, _): message.content
                default: nil
                }
            }
        }
    }

    /// `written` is on the screen, `text` is said after it, and all of it is in one file in the data area in use.
    @MainActor
    private static func goOn(_ id: Conversation.ID, on screen: Screen, after written: inout [String], with text: String, phone: Phone) async throws {
        let before = written
        try? await ConvTest.waitUntil { screen.chatView.conversationIdentifier == id && screen.texts == before }
        let session = try #require(screen.chatView.currentMessageListView?.session)
        let area = try #require(FDConvDataArea.activeArea)
        print("\(text): on the screen \(screen.texts), \(session.loadState.value), file \(session.engine?.store.packageURL.path ?? "none")")
        #expect(screen.texts == before, "on the screen before \"\(text)\": \(screen.texts), \(session.loadState.value)")
        #expect(session.engine?.store.packageURL.path.hasPrefix(area.conversationsURL.path) == true, "in the data area in use")

        session.appendNewMessage(role: .user) { $0.update(\.document, to: text) }
        session.save()
        session.notifyMessagesDidChange()
        written.append(text)
        let after = written
        try? await ConvTest.waitUntil { screen.texts == after }
        #expect(screen.texts == after, "on the screen after \"\(text)\": \(screen.texts)")
        await phone.settle()
        let files = FDConvStore.packageItems(root: area.conversationsURL).compactMap { item -> [String]? in
            guard let data = try? Data(contentsOf: ConversationPackage.jsonlURL(package: item.url)),
                  ConversationFileContents.parse(data).header?.id?.lowercased() == id.lowercased() else { return nil }
            return messages(in: data)
        }
        #expect(files == [after], "its files after \"\(text)\": \(files)")
    }

    // MARK: Reading A Data Area

    /// What `root` holds, by the names in `labels` (by lowercased id), sorted.
    private static func contents(of root: URL, labels: [String: String]) -> [String] {
        var ids = FDConvStore.packageItems(root: root.appendingPathComponent("Conversations", isDirectory: true)).map { item in
            let data = (try? Data(contentsOf: ConversationPackage.jsonlURL(package: item.url))) ?? Data()
            return ConversationFileContents.parse(data).header?.id ?? item.name
        }
        for folder in ["Models", "MCP", "Templates"] {
            ids += DataAreaItems.list(in: root.appendingPathComponent(folder, isDirectory: true)).map { ($0.name as NSString).deletingPathExtension }
        }
        return ids.map { labels[$0.lowercased()] ?? "unknown: \($0)" }.sorted()
    }

    /// The deletion markers of `root`, named the same way.
    private static func markers(in root: URL, labels: [String: String]) -> [String] {
        DataAreaItems.list(in: root.appendingPathComponent("Deleted", isDirectory: true)).map { item in
            labels[item.name.lowercased()] ?? labels[(item.name as NSString).deletingPathExtension.lowercased()] ?? "unknown: \(item.name)"
        }.sorted()
    }

    // MARK: A Conversation's File

    private static func chatFile(id: String, title: String, messages: [String]) throws -> Data {
        let header = PISessionHeader(id: id, timestamp: ConversationTimestamp.string(milliseconds: F.creationMs))
        var file = try ConversationFileWriter.newFile(header: header)
        file = try ConversationFileWriter.appending(
            ConversationEntry(id: "title", parentId: nil, timestamp: ConversationTimestamp.string(milliseconds: F.creationMs + 1), body: .sessionInfo(name: title)),
            to: file,
        )
        return try appending(messages, to: file)
    }

    /// `texts` said in turn, the person first, after what the file has.
    private static func appending(_ texts: [String], to file: Data) throws -> Data {
        var file = file
        for (index, text) in texts.enumerated() {
            let lines = ConversationFileContents.parse(file).lines
            let ms = F.creationMs + Int64(lines.count) + 1
            let id = "m\(lines.count)"
            let entry = if index.isMultiple(of: 2) {
                ConvArea.user(id, parent: lines.last?.id, ms: ms, text: text)
            } else {
                ConversationEntry(
                    id: id, parentId: lines.last?.id, timestamp: ConversationTimestamp.string(milliseconds: ms),
                    body: .message(.assistant(PIAssistantMessage(
                        content: [.text(PITextContent(text: text))], api: "openai-completions", provider: "test", model: "test", stopReason: "stop", timestamp: ms,
                    ))),
                )
            }
            file = try ConversationFileWriter.appending(entry, to: file)
        }
        return file
    }

    /// The texts of the messages in a conversation's file, in the order they are written.
    private static func messages(in file: Data) -> [String] {
        ConversationFileContents.parse(file).lines.compactMap { line in
            guard let entry = try? ConversationEntry(json: line.json), case let .message(message) = entry.body else { return nil }
            let blocks: [PIContentBlock]
            switch message {
            case let .user(user):
                switch user.content {
                case let .text(text): return text
                case let .blocks(found): blocks = found
                }
            case let .assistant(assistant): blocks = assistant.content
            default: return nil
            }
            return blocks.compactMap { if case let .text(text) = $0 { text.text } else { nil } }.joined()
        }
    }

    // MARK: The App On A Sandbox

    @MainActor
    private static func withPhone(_ label: String, _ body: @MainActor (Phone) async throws -> Void) async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        let phone = try Phone(sandbox: Sandbox(label))
        do {
            try await body(phone)
        } catch {
            await phone.restore()
            phone.sandbox.finish()
            throw error
        }
        await phone.restore()
        phone.sandbox.finish()
    }

    private struct NoOldHistory: LegacyCloudKitPulling {
        func pull(sinceChangeToken _: Data?, force _: Bool, timeout _: TimeInterval) async -> LegacyCloudKitPullResult { .skipped }
    }

    /// The app, launched and quit on a sandbox by the calls `AppDelegate` makes; `restore()` gives the test host its own
    /// state back (as `AppTestHarness` of `DataAreaSettingsReviewFixesTests`).
    @MainActor
    private final class Phone {
        let sandbox: Sandbox
        let signedIn = OSAllocatedUnfairLock(initialState: false)
        /// Set: signed in to another account, with this container.
        let otherContainer = OSAllocatedUnfairLock<URL?>(initialState: nil)
        private let secretStore = SecretStore(backend: FakeKeychainBackend())
        private let emptyLegacyReader: LegacySQLiteReader
        private let previousEnvironment: AppEnvironment.Container?

        private let rootSource = FDConvSession.packageRootSource
        private let prepare = ConversationManager.prepareDataAreaAtLaunch
        private let syncEnabled = SyncSettings.isSyncEnabled
        private let guide = ConversationManager.shouldShowGuideMessage
        private let modelSecrets = ModelManager.shared.secretStore
        private let serverSecrets = MCPService.shared.secretStore
        private let connectionFactory = MCPService.shared.connectionFactory
        private let autoCreates = ConversationSelectionView.autoCreatesInitialConversationWhenEmpty

        init(sandbox: Sandbox) {
            self.sandbox = sandbox
            ChatSelection.shared.select(.none)
            ConversationSelectionView.autoCreatesInitialConversationWhenEmpty = false
            emptyLegacyReader = LegacySQLiteReader(databaseDir: sandbox.folder.appendingPathComponent("EmptyLegacyDB", isDirectory: true))
            previousEnvironment = AppEnvironment.swapForTesting(.init(legacyDatabase: emptyLegacyReader))
        }

        /// The app runs on `sandbox` from the next launch on.
        func install(on sandbox: Sandbox) {
            let signedIn = signedIn
            let directories = sandbox.directories
            FDConvDataArea.resetForTesting()
            FDConvDataArea.directoriesProvider = { directories }
            FDConvDataArea.versionProviderFactory = { FakeVersionProvider() }
            let otherContainer = otherContainer
            FDConvDataArea.environmentProvider = { sync in
                let own = sandbox.environment(iCloud: signedIn.withLock { $0 }, syncEnabled: sync)
                guard own.ubiquityContainer != nil, let other = otherContainer.withLock({ $0 }) else { return own }
                return DataAreaEnvironment(ubiquityContainer: other, ubiquityIdentityToken: Data("another account".utf8), syncEnabled: sync, isDebug: own.isDebug)
            }
            FDConvSession.packageRootSource = .init(resolve: { try FDConvDataArea.conversationsRoot() }, state: { FDConvDataArea.rootState() })
            ConversationManager.prepareDataAreaAtLaunch = { _ = try FDConvDataArea.prepare() }
            ConversationManager.shouldShowGuideMessage = false
            ModelManager.shared.secretStore = secretStore
            MCPService.shared.secretStore = secretStore
            MCPService.shared.connectionFactory = { _ in MCPTestSpy() }
            let coordinator = DataAreaMigrationCoordinator.shared
            coordinator.configurationProvider = {
                var configuration = DataAreaMigrationOrchestrator.Configuration()
                configuration.skipLegacyCloudPull = true
                return configuration
            }
            coordinator.cloudPullerFactory = { NoOldHistory() }
            let appGroupModels = self.sandbox.folder.appendingPathComponent("AppGroup/Models/Cloud", isDirectory: true)
            let localModels = self.sandbox.folder.appendingPathComponent("LocalModels", isDirectory: true)
            DataMaintenance.secretStore = secretStore
            DataMaintenance.appGroupCloudModelsURL = { appGroupModels }
            DataMaintenance.localModelDirProvider = { localModels }
            DataMaintenance.evaluationDeleteHandler = { _ in }
        }

        func launch() async {
            DataAreaMigrationCoordinator.shared.startAtLaunch(awaitUserConfirmationOnFirstUpgrade: false)
            DataAreaSyncStatusMonitor.shared.start()
            await DataAreaMigrationCoordinator.shared.waitForBackgroundMigration()
            await ConversationManager.shared.conversationFilesListed()
            if let area = FDConvDataArea.activeArea { sandbox.track(area) }
            await settle()
        }

        func quit() async {
            await settle()
            ChatSelection.shared.select(.none)
            ConversationSessionManager.shared.closeAndInvalidateAllSessions()
            await DataAreaMigrationCoordinator.shared.resetForTesting()
            await ConversationManager.shared.files.resetAndStopReconciler()
            await SmallFilesCoordinator.shared.deactivate()
            await DataAreaQueue.drainAllQueues()
            DataAreaSyncStatusMonitor.shared.resetForTesting()
        }

        func restore() async {
            DataAreaFiles.accessProbe = nil
            await quit()
            FDConvDataArea.resetForTesting()
            DataAreaStorageQuotaTracker.shared.reset()
            DataMaintenance.resetHooksForTesting()
            emptyLegacyReader.close()
            AppEnvironment.restoreForTesting(previousEnvironment)
            SyncSettings.setSyncEnabled(syncEnabled)
            ConversationManager.shouldShowGuideMessage = guide
            FDConvSession.packageRootSource = rootSource
            ConversationManager.prepareDataAreaAtLaunch = prepare
            ModelManager.shared.secretStore = modelSecrets
            MCPService.shared.secretStore = serverSecrets
            MCPService.shared.connectionFactory = connectionFactory
            ConversationSelectionView.autoCreatesInitialConversationWhenEmpty = autoCreates
            ConversationManager.shared.scanAll()
            ModelManager.shared.cloudModels.send(ModelManager.shared.scanCloudModels())
            MCPService.shared.updateFromDatabase()
            ChatTemplateManager.shared.reloadFromStorage()
        }

        /// A new chat with `texts` said in turn, the person first, written to its file.
        func makeChat(_ title: String, saying texts: [String]) async -> Conversation.ID {
            let id = ConversationManager.shared.createNewConversation {
                $0.update(\.title, to: title)
                $0.update(\.shouldAutoRename, to: false)
            }.id
            let session = ConversationSessionManager.shared.session(for: id)
            await session.waitUntilOpen()
            for (index, text) in texts.enumerated() {
                session.appendNewMessage(role: index.isMultiple(of: 2) ? .user : .assistant) { $0.update(\.document, to: text) }
                session.save()
                session.notifyMessagesDidChange()
            }
            await settle()
            return id
        }

        /// Every write is on disk, the index has it, and the list shows it.
        func settle() async {
            await DataAreaQueue.drainAllQueues()
            await SmallFilesCoordinator.shared.waitForPendingWrites()
            await ConversationManager.shared.files.activeReconciler?.waitUntilIdle()
            await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
            // An unfinished migration shows what it moved up to a second later.
            await MainActor.run { ConversationManager.shared.showWaitingChanges() }
        }
    }
}
