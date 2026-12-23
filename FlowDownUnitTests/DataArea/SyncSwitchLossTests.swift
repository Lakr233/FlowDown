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
        // Today: iCloud holds nothing any more, only 5 deletion markers, and the app is empty.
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
        // Today: the other chat, the model, the server and the template are gone from iCloud as well.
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
        // Today: the list is empty, the chat is only in LocalData, and the status is .synced ("Up to date with iCloud.").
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
        // Today: the chat has only "Question" and "Answer"; the later two are only in LocalData, and the status is .synced.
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
        // Today: one of the two chats is missing, it is only in LocalData, and the status is .synced.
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
        private var syncSetting: Bool?
        private var failure: Error?

        init(source: Sandbox, target: Sandbox) {
            self.source = source
            self.target = target
        }

        /// The sync setting saved at that moment; nil when the moment never came.
        var savedSyncSetting: Bool? { lock.withLock { syncSetting } }
        var error: Error? { lock.withLock { failure } }

        func look() {
            lock.withLock {
                guard syncSetting == nil else { return }
                let moved = FDConvStore.packageItems(root: source.container.appendingPathComponent("FlowDown/Conversations", isDirectory: true))
                let left = FDConvStore.packageItems(root: source.directories.localData.appendingPathComponent("Conversations", isDirectory: true))
                guard moved.count == 1, left.count == 1 else { return }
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
            FDConvDataArea.environmentProvider = { sync in sandbox.environment(iCloud: signedIn.withLock { $0 }, syncEnabled: sync) }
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
            DataMaintenance.evaluationDeleteHandler = {}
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

        /// Every write is on disk, the index has it, and the main thread took what was published.
        func settle() async {
            await DataAreaQueue.drainAllQueues()
            await SmallFilesCoordinator.shared.waitForPendingWrites()
            await ConversationManager.shared.files.activeReconciler?.waitUntilIdle()
            await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        }
    }
}
