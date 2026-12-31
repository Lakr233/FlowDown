import AppIntents
@testable import ChatClientKit
import Combine
import ConfigurableKit
@preconcurrency @testable import FlowDown
import Foundation
import KWWKAgent
import KWWKAI
import OrderedCollections
import os
@testable import Storage
import Testing
import UIKit

/// The data area is switched while conversations are in use: the iCloud Sync switch, and signing in to iCloud with it on.
@Suite(.serialized, .globalAppState)
struct SwitchedWhileInUseTests {
    typealias Script = FDConvSessionTests.Script

    enum Switch: String, CaseIterable, Sendable {
        case on, off, signIn

        /// Returns the data area in use after it.
        @MainActor
        func make(on device: SyncedDevice) async throws -> any DataArea {
            switch self {
            case .on: try await device.setSync(true)
            case .off: try await device.setSync(false)
            case .signIn: try await device.changeAccount(container: device.sandbox.container, token: DataAreaSandbox.tokenA)
            }
        }
    }

    // MARK: A Full Disk

    @Test(arguments: Switch.allCases) @MainActor
    func `everything said while the disk was full is stored before the switch, once there is space again`(_ change: Switch) async throws {
        try await Self.withFullDisk("space-again", before: change) { device, session, faults in
            faults.stop()
            let area = try await change.make(on: device)
            try #require(area.kind == (change == .off ? .local : .iCloud))
            #expect(Self.messages(of: session.id, in: area) == Self.saidOnFullDisk)
            let opened = ConversationSessionManager.shared.session(for: session.id)
            await opened.waitUntilOpen()
            #expect(Self.shown(opened) == Self.saidOnFullDisk)
        }
    }

    @Test(arguments: Switch.allCases) @MainActor
    func `the data area is not switched while something that was said cannot be stored`(_ change: Switch) async throws {
        try await Self.withFullDisk("still-full", before: change) { device, session, faults in
            let before = try #require(FDConvDataArea.activeArea)
            let wasEnabled = SyncSettings.isSyncEnabled
            if change == .signIn {
                _ = try await change.make(on: device)
            } else {
                await #expect(throws: CocoaError.self) { _ = try await change.make(on: device) }
            }
            #expect(FDConvDataArea.activeArea === before)
            #expect(SyncSettings.isSyncEnabled == wasEnabled)
            #expect(ConversationSessionManager.shared.cachedSession(for: session.id) === session)
            #expect(Self.shown(session) == Self.saidOnFullDisk)

            faults.stop()
            Self.say(["Still there?"], in: session)
            await device.settle()
            let written = Self.saidOnFullDisk + ["Still there?"]
            #expect(Self.messages(of: session.id, in: before) == written)
            let area = try await change.make(on: device)
            #expect(area.kind == (change == .off ? .local : .iCloud))
            #expect(Self.messages(of: session.id, in: area) == written)
        }
    }

    private static let saidOnFullDisk = ["Question", "Answer", "How much water?", "350 g.", "And salt?", "7 g."]

    /// The last two questions and their answers cannot be written.
    @MainActor
    private static func withFullDisk(
        _ label: String, before change: Switch, _ body: @MainActor (SyncedDevice, ConversationSession, ReplyKeptTests.WriteFaults) async throws -> Void,
    ) async throws {
        try await withDevice(label, before: change) { device in
            let session = await makeChat("Bread", on: device)
            let store = try #require(session.engine?.store)
            let area = try #require(FDConvDataArea.activeArea)
            try await ReplyKeptTests.withWriteFaults(session.id) { faults in
                faults.fail(next: .max)
                say(Array(saidOnFullDisk.dropFirst(2)), in: session)
                try await ReplyKeptTests.quiet(store)
                try #require(store.unwrittenError != nil)
                try #require(messages(of: session.id, in: area) == Array(saidOnFullDisk.prefix(2)))
                try await body(device, session, faults)
            }
        }
    }

    // MARK: A Reply That Does Not Stop

    @Test(arguments: [Switch.off, .signIn]) @MainActor
    func `what arrived of a reply that does not stop in time is in the conversation after the switch`(_ change: Switch) async throws {
        try await Self.withUnstoppableReply("runs-on", before: change) { device, session, reply in
            let draft = try #require(session.engine).store.replyDraftURL
            let area = try await change.make(on: device)
            #expect(!reply.finished.value, "it still runs")
            let texts = ["Question", "Answer", "Tell me.", "Partial"]
            let opened = ConversationSessionManager.shared.session(for: session.id)
            await opened.waitUntilOpen()
            #expect(opened !== session)
            #expect(Self.shown(opened) == texts)

            reply.door.open()
            try await ConvTest.waitUntil(timeout: .seconds(30)) { reply.finished.value }
            await device.settle()
            #expect(Self.messages(of: session.id, in: area) == texts)
            #expect(!DataAreaFixtures.exists(draft))
        }
    }

    /// Neither was in the conversation yet. `inTime`: the reply ends while the switch waits for it.
    @Test(arguments: [(Switch.off, false), (.signIn, false), (.off, true)]) @MainActor
    func `messages that wait for a reply to stop are in the composer after the switch, before what is typed since`(_ change: Switch, inTime: Bool) async throws {
        try await Self.withUnstoppableReply("waits-behind-\(inTime)", before: change) { device, session, reply in
            let id = session.id
            let finished = try Self.sendBehind(reply, in: session)
            defer { ConversationManager.shared.setRichEditorObject(identifier: id, nil) }
            let all = "First behind it\n\nSecond behind it\n\nTyped since"
            #expect(await Self.stored(id) == [all])
            let switching = Task { try await change.make(on: device) }
            if inTime {
                try await ConvTest.waitUntil(timeout: .seconds(30)) { DataAreaSwitchCoordinator.shared.isHoldingChats }
                reply.door.open()
            }
            let area = try await switching.value
            #expect(reply.finished.value == inTime)
            #expect(ConversationManager.shared.getRichEditorObject(identifier: id)?.text == all)

            reply.door.open()
            try await ConvTest.waitUntil(timeout: .seconds(30)) { reply.finished.value && finished.allSatisfy(\.value) }
            await device.settle()
            #expect(ConversationManager.shared.getRichEditorObject(identifier: id)?.text == all)
            #expect(await Self.stored(id) == [all])
            #expect(Self.messages(of: id, in: area) == ["Question", "Answer", "Tell me.", "Partial"])
        }
    }

    @Test @MainActor
    func `control, a message that waits for a reply to stop is not kept when its conversation is deleted`() async throws {
        try await Self.withUnstoppableReply("waits-deleted", before: .off) { device, session, reply in
            let finished = try Self.sendBehind(reply, in: session)
            ConversationManager.shared.deleteConversation(identifier: session.id)
            reply.door.open()
            try await ConvTest.waitUntil(timeout: .seconds(30)) { reply.finished.value && finished.allSatisfy(\.value) }
            await device.settle()
            #expect(ConversationManager.shared.getRichEditorObject(identifier: session.id) == nil)
            #expect(await Self.stored(session.id) == [])
        }
    }

    /// The next start of the app takes what arrived of the reply from its draft. `endsBefore`: the reply ends before
    /// everything is erased.
    @Test(arguments: [true, false]) @MainActor
    func `messages that wait for a reply that does not stop stay, as its draft does, until everything is erased`(endsBefore: Bool) async throws {
        try await Self.withUnstoppableReply("erase-refused-\(endsBefore)", before: .off) { device, session, reply in
            let id = session.id
            let area = try #require(FDConvDataArea.activeArea)
            let draft = try #require(session.engine).store.replyDraftURL
            try await ConvTest.waitUntil(timeout: .seconds(15)) { DataAreaFixtures.exists(draft) }
            let finished = try Self.sendBehind(reply, in: session)
            defer { ConversationManager.shared.setRichEditorObject(identifier: id, nil) }
            func end() async throws {
                reply.door.open()
                try await ConvTest.waitUntil(timeout: .seconds(30)) { reply.finished.value && finished.allSatisfy(\.value) }
                await device.settle()
            }
            let package = try #require(FDConvStore.existingPackage(conversationId: id, root: area.conversationsURL))
            defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: package.path) }
            try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: package.path)
            await #expect(throws: (any Error).self) { try await DataMaintenance.eraseAllData() }
            #expect(!reply.finished.value, "it still runs")
            if endsBefore { try await end() }
            #expect(ConversationManager.shared.getRichEditorObject(identifier: id)?.text == "First behind it\n\nSecond behind it\n\nTyped since")
            #expect(DataAreaFixtures.exists(draft))

            // Not before: the conversation is marked as deleted by now, and goes with its draft as soon as it can.
            try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: package.path)
            try await DataMaintenance.eraseAllData()
            if !endsBefore { try await end() }
            #expect(ConversationManager.shared.getRichEditorObject(identifier: id) == nil)
            #expect(await Self.stored(id) == [])
            #expect(!DataAreaFixtures.exists(draft))
            #expect(device.conversationIds(in: area) == [])
        }
    }

    /// When the rest of a reply arrives that ran when the person asked to erase everything.
    enum Rest: CaseIterable, Sendable { case onceItIsStopped, whileItsConversationGoes, whenAllIsGone }

    @Test(arguments: [Switch.off, .on], Rest.allCases) @MainActor
    func `everything is erased while a reply arrives in the open conversation, and nothing of it comes back`(_ inUse: Switch, rest: Rest) async throws {
        try await Self.withUnstoppableReply("erase-streaming-\(rest)", before: inUse) { device, session, reply in
            let id = session.id
            let area = try #require(FDConvDataArea.activeArea)
            let draft = try #require(session.engine).store.replyDraftURL
            try await ConvTest.waitUntil(timeout: .seconds(15)) { DataAreaFixtures.exists(draft) }
            let package = try #require(FDConvStore.existingPackage(conversationId: id, root: area.conversationsURL)).standardizedFileURL.path
            ChatSelection.shared.select(id)
            let task = try #require(session.currentTask)

            let hold = rest == .whileItsConversationGoes
                ? Hold { $0.standardizedFileURL.path == package && DataEraser.shared.latest?.step == .conversations } : nil
            defer { hold?.end() }
            let erase = Task { try await DataMaintenance.eraseAllData() }
            try await ConvTest.waitUntil(timeout: .seconds(30)) { task.isCancelled }
            switch rest {
            case .onceItIsStopped:
                reply.door.open()
            case .whileItsConversationGoes:
                try await hold?.reached()
                #expect(!reply.finished.value && device.titlesInApp.isEmpty && ChatSelection.shared.latestSelection.identifier == nil)
                reply.door.open()
                // It may end only once its conversation is gone.
                try? await ConvTest.waitUntil(timeout: .seconds(2)) { reply.finished.value }
                hold?.end()
            case .whenAllIsGone: break
            }
            try await erase.value
            if rest == .whenAllIsGone {
                #expect(!reply.finished.value, "it still runs")
                reply.door.open()
            }
            try await ConvTest.waitUntil(timeout: .seconds(30)) { reply.finished.value }
            await device.settle()

            // Instead of the introduction, which the first chat after an erase is.
            ConversationManager.shouldShowGuideMessage = false
            let new = await Self.makeChat("New", on: device).id
            @MainActor func expectOnlyNew(_ comment: Comment) {
                #expect(device.titlesInApp == ["New"], comment)
                #expect(device.conversationIds(in: area) == [new.lowercased()], comment)
                #expect(!DataAreaFixtures.exists(draft), comment)
                #expect(ConversationManager.shared.getRichEditorObject(identifier: id) == nil, comment)
            }
            #expect(DataEraser.shared.latest == .init(step: .finished, erased: 1, total: 1, isSynced: inUse == .off))
            expectOnlyNew("once it is erased")
            await device.startAgain()
            expectOnlyNew("at the next launch")
        }
    }

    @Test @MainActor
    func `control, nothing is kept of a reply that does not stop when its conversation is deleted`() async throws {
        try await Self.withUnstoppableReply("deleted", before: .off) { device, session, reply in
            let draft = try #require(session.engine).store.replyDraftURL
            try await ConvTest.waitUntil(timeout: .seconds(15)) { DataAreaFixtures.exists(draft) }
            ConversationManager.shared.deleteConversation(identifier: session.id)
            await device.settle()
            reply.door.open()
            try await ConvTest.waitUntil(timeout: .seconds(30)) { reply.finished.value }
            await device.settle()
            #expect(!DataAreaFixtures.exists(draft))
            let area = try #require(FDConvDataArea.activeArea)
            #expect(device.conversationIds(in: area) == [])
        }
    }

    /// Two messages while the reply still runs, and one that is typed and not sent.
    @MainActor
    private static func sendBehind(_: RunningReply, in session: ConversationSession) throws -> [ConvTest.Flag] {
        let modelID = try #require(ModelManager.shared.cloudModels.value.first?.id)
        let finished = [ConvTest.Flag(), ConvTest.Flag()]
        send("First behind it", in: session, modelID: modelID, finished: finished[0])
        send("Second behind it", in: session, modelID: modelID, finished: finished[1])
        ConversationManager.shared.setRichEditorObject(identifier: session.id, .init(text: "Typed since"))
        return finished
    }

    private struct RunningReply {
        let door = Door()
        let finished = ConvTest.Flag()
    }

    /// "Partial" has arrived of a reply that Stop does not reach until `door` is opened.
    @MainActor
    private static func withUnstoppableReply(
        _ label: String, before change: Switch, _ body: @MainActor (SyncedDevice, ConversationSession, RunningReply) async throws -> Void,
    ) async throws {
        try await withDevice(label, before: change) { device in
            let modelID = await makeModel(on: device)
            let session = await makeChat("Bread", on: device)
            let reply = RunningReply()
            let runAgent = FDConvSession.runAgent
            defer {
                FDConvSession.runAgent = runAgent
                reply.door.open()
            }
            FDConvSession.runAgent = { agent in
                // Told after the conversation, which has taken what arrived by then.
                let unsubscribe = agent.subscribe { event, _ in
                    guard case let .messageUpdate(message, _) = event else { return }
                    let hasText = message.content.contains { if case let .text(text) = $0 { !text.text.isEmpty } else { false } }
                    if hasText { await reply.door.pass() }
                }
                defer { unsubscribe() }
                try await agent.continue()
            }
            session.engine?.httpClient = Script([.held(
                [Script.chunk(["role": "assistant", "content": "Partial"])], then: [Script.chunk([:], finish: "stop"), Script.done],
            )])
            send("Tell me.", in: session, modelID: modelID, finished: reply.finished)
            try await ConvTest.waitUntil(timeout: .seconds(30)) { shown(session).last == "Partial" }
            try await body(device, session, reply)
        }
    }

    // MARK: Opened and Sent During the Switch

    @Test(arguments: [Switch.on, .signIn]) @MainActor
    func `a message sent while the conversations are moved into iCloud is in its conversation there`(_ change: Switch) async throws {
        try await Self.withDevice("sent-meanwhile", before: change) { device in
            let modelID = await Self.makeModel(on: device)
            let id = await Self.makeChat("Bread", on: device).id
            let local = try #require(FDConvDataArea.activeArea)
            try await Self.withoutRequests { runs in
                let hold = Hold(at: device.placeAfterConversations)
                defer { hold.end() }
                let switching = Task { try await change.make(on: device) }
                try await hold.reached()

                let finished = ConvTest.Flag()
                Self.send("Sent meanwhile", in: ConversationSessionManager.shared.session(for: id), modelID: modelID, finished: finished)
                try? await ConvTest.waitUntil(timeout: .seconds(2)) { finished.value }
                #expect(!finished.value, "it waits for the switch")
                hold.end()
                let area = try await switching.value
                try #require(area.kind == .iCloud)
                try? await ConvTest.waitUntil(timeout: .seconds(30)) { finished.value }
                #expect(finished.value)
                await device.settle()
                #expect(Self.messages(of: id, in: area) == ["Question", "Answer", "Sent meanwhile"])
                #expect(device.conversationIds(in: local) == [])
                #expect(runs.all.count == 1)
            }
        }
    }

    @Test(arguments: Switch.allCases) @MainActor
    func `a conversation renamed during the switch has its new title after it`(_ change: Switch) async throws {
        try await Self.withDevice("renamed-meanwhile", before: change) { device in
            let id = await Self.makeChat("Bread", on: device).id
            ConversationManager.shared.editConversation(identifier: id) { $0.update(\.shouldAutoRename, to: true) }
            await device.settle()
            if change != .off { _ = await Self.makeModel(on: device) }
            let hold = change == .off ? Hold { $0.path.contains("/LocalData/Conversations/") } : Hold(at: device.placeAfterConversations)
            defer { hold.end() }
            let switching = Task { try await change.make(on: device) }
            try await hold.reached()
            #expect(DataAreaSwitchCoordinator.shared.isHoldingChats)

            Self.renameAndFavorite(id)
            try? await ConvTest.waitUntil(timeout: .seconds(1)) { false }
            hold.end()
            let area = try await switching.value
            try #require(area.kind == (change == .off ? .local : .iCloud))
            await device.settle()
            #expect(device.titlesInApp == ["Rye bread"])
            #expect(ConversationManager.shared.conversation(identifier: id)?.isFavorite == true)
            let package = try #require(FDConvStore.existingPackage(conversationId: id, root: area.conversationsURL))
            #expect(try ConversationInfo(contents: ConvArea.contents(package)).title == "Rye bread")
            #expect(Self.messages(of: id, in: area) == ["Question", "Answer"])
        }
    }

    /// Off: it stays behind in iCloud, the list has it no more. On: iCloud's copy is not downloaded, the list has that one,
    /// by its place.
    @Test(arguments: [Switch.off, .on]) @MainActor
    func `a conversation that is not downloaded keeps what is changed in it during the switch`(_ change: Switch) async throws {
        try await Self.withDevice("renamed-not-downloaded", before: change) { device in
            let manager = ConversationManager.shared
            let id = await Self.makeChat("Bread", on: device).id
            manager.editConversation(identifier: id) { $0.update(\.shouldAutoRename, to: true) }
            await device.settle()
            let before = try #require(FDConvDataArea.activeArea)
            let path = try #require(manager.files.packagePath(for: id))
            let jsonl = try Data(contentsOf: ConversationPackage.jsonlURL(package: before.conversationsURL.appendingPathComponent(path, isDirectory: true)))
            let package = device.sandbox.container.appendingPathComponent("FlowDown/Conversations/\(path)", isDirectory: true)
            let placeholder = try DataAreaFixtures.placeholder(for: package)
            if change == .off {
                ConversationSessionManager.shared.closeAndInvalidateAllSessions()
                await DataAreaQueue.drainAllQueues()
                try FileManager.default.removeItem(at: package)
                try await Self.listAgain(on: device)
                try #require(manager.isConversationDownloading(id))
                _ = await Self.makeChat("Butter", on: device)
            } else {
                _ = await Self.makeModel(on: device)
            }

            let hold = change == .off ? Hold { $0.path.contains("/LocalData/Conversations/") } : Hold(at: device.placeAfterConversations)
            defer { hold.end() }
            let switching = Task { try await change.make(on: device) }
            try await hold.reached()
            Self.renameAndFavorite(id)
            hold.end()
            _ = try await switching.value
            await device.settle()
            try #require(manager.conversation(identifier: id) == nil)

            let title = change == .off ? "Rye bread" : "Rye loaf"
            if change == .off {
                _ = try await device.setSync(true)
            } else {
                // Named once more, in the row it has until it is downloaded. This edit has only its place, the first only its id.
                let row = ConversationIndex.placeholderId(forPackagePath: path)
                try #require(manager.conversation(identifier: row) != nil)
                manager.editConversation(identifier: row) { $0.update(\.title, to: title) }
                await device.settle()
            }
            let area = try #require(FDConvDataArea.activeArea)
            try #require(area.kind == .iCloud)
            try ConversationPackage.write(jsonl: jsonl, attachments: [:], to: package)
            try FileManager.default.removeItem(at: placeholder)
            try await Self.listAgain(on: device)
            try await ConvTest.waitUntil(timeout: .seconds(30)) { manager.conversation(identifier: id) != nil && !manager.isConversationDownloading(id) }
            #expect(manager.conversation(identifier: id)?.title == title)
            #expect(manager.conversation(identifier: id)?.isFavorite == true)
            #expect(try ConversationInfo(contents: ConvArea.contents(package)).title == title)
            #expect(Self.messages(of: id, in: area) == ["Question", "Answer"])
            #expect(PendingConversationEdits.all(in: PendingConversationEdits.fileURL(root: area.conversationsURL)).isEmpty)
        }
    }

    @Test(arguments: Switch.allCases) @MainActor
    func `what is changed during the switch is there when the app is closed before it is over`(_ change: Switch) async throws {
        try await Self.withDevice("changed-closed", before: change) { device in
            let manager = ConversationManager.shared
            let id = await Self.makeChat("Bread", on: device).id
            manager.editConversation(identifier: id) { $0.update(\.isFavorite, to: true) }
            await device.settle()
            if change != .off { _ = await Self.makeModel(on: device) }
            let hold = change == .off ? Hold { $0.path.contains("/LocalData/Conversations/") } : Hold(at: device.placeAfterConversations)
            defer { hold.end() }
            let switching = Task { try await change.make(on: device) }
            try await hold.reached()
            manager.editConversation(identifier: id) { $0.update(\.title, to: "Rye bread") }
            manager.editConversation(identifier: id) { $0.update(\.isFavorite, to: false) }
            // Stored on the conversation's queue. Read from the file: `all(in:)` also has what is only in memory.
            let edits = try PendingConversationEdits.fileURL(root: #require(manager.dataAreaConversationsRoot()))
            try? await ConvTest.waitUntil(timeout: .seconds(15)) {
                let stored = try? JSONDecoder().decode([PendingConversationEdit].self, from: Data(contentsOf: edits))
                return stored?.contains { $0.conversationId == id.lowercased() && $0.title == "Rye bread" && $0.isFavorite == false } == true
            }

            // The files as they are now, and the stored choice.
            let sandbox = device.sandbox, isSyncOn = SyncSettings.isSyncEnabled
            let places = [("closed-support", sandbox.directories.applicationSupport), ("closed-container", sandbox.container)]
            for (name, place) in places { try FileManager.default.copyItem(at: place, to: sandbox.folder.appendingPathComponent(name)) }
            hold.end()
            _ = try await switching.value
            var failure: Error?
            await device.startAgain {
                do {
                    for (name, place) in places {
                        try FileManager.default.removeItem(at: place)
                        try FileManager.default.copyItem(at: sandbox.folder.appendingPathComponent(name), to: place)
                    }
                    SyncSettings.setSyncEnabled(isSyncOn)
                } catch { failure = error }
            }
            if let failure { throw failure }
            await DataAreaSwitchCoordinator.shared.runSerializedOperation {}
            await device.settle()

            let area = try #require(FDConvDataArea.activeArea)
            try #require(area.kind == .iCloud)
            let shown = try #require(manager.conversation(identifier: id))
            #expect(shown.title == "Rye bread" && !shown.isFavorite)
            let package = try #require(FDConvStore.existingPackage(conversationId: id, root: area.conversationsURL))
            let isWaiting = { !PendingConversationEdits.all(in: PendingConversationEdits.fileURL(root: area.conversationsURL)).isEmpty }
            try? await ConvTest.waitUntil(timeout: .seconds(15)) { !isWaiting() }
            #expect(!isWaiting())
            let info = try ConversationInfo(contents: ConvArea.contents(package))
            #expect(info.title == "Rye bread" && info.isFavorite == false)
        }
    }

    /// `duringSwitch`: while the account changes, or in a menu that is still open after it. The conversation is not in the list then.
    @Test(arguments: [true, false]) @MainActor
    func `a favourite and an icon taken back while the account changes are gone once the conversation is back`(duringSwitch: Bool) async throws {
        try await Self.withDevice("taken-back-\(duringSwitch)", before: .off) { device in
            let manager = ConversationManager.shared
            let id = await Self.makeChat("Bread", on: device).id
            manager.editConversation(identifier: id) {
                $0.update(\.isFavorite, to: true)
                $0.update(\.icon, to: ConversationIcon.data(emoji: "🍞"))
            }
            await device.settle()
            func takeBack() {
                manager.editConversation(identifier: id) { $0.update(\.isFavorite, to: false) }
                manager.editConversation(identifier: id) { $0.update(\.icon, to: .init()) }
            }

            let other = device.containerB
            let hold = Hold { $0.path.contains("/containerB/") }
            defer { hold.end() }
            let switching = Task { try await device.changeAccount(container: other, token: DataAreaSandbox.tokenB) }
            try await hold.reached()
            if duringSwitch { takeBack() }
            hold.end()
            _ = try await switching.value
            try #require(manager.conversation(identifier: id) == nil)
            if !duringSwitch { takeBack() }
            await device.settle()

            let own = try await device.changeAccount(container: device.sandbox.container, token: DataAreaSandbox.tokenA)
            let package = try #require(FDConvStore.existingPackage(conversationId: id, root: own.conversationsURL))
            try? await ConvTest.waitUntil(timeout: .seconds(15)) { (try? ConversationInfo(contents: ConvArea.contents(package)).isFavorite) == false }
            await device.settle()
            let shown = try #require(manager.conversation(identifier: id))
            #expect(shown.title == "Bread" && !shown.isFavorite && shown.icon.isEmpty)
            let info = try ConversationInfo(contents: ConvArea.contents(package))
            #expect(info.isFavorite == false && info.icon == .removed)
        }
    }

    @Test(arguments: Switch.allCases, [false, true]) @MainActor
    func `a conversation deleted during the switch stays deleted, also when the app is closed before it is over`(_ change: Switch, isClosed: Bool) async throws {
        try await Self.withDevice("deleted-meanwhile-\(isClosed)", before: change) { device in
            let id = await Self.makeChat("Bread", on: device).id, kept = await Self.makeChat("Milk", on: device).id
            _ = await Self.makeModel(on: device)
            let path = try #require(ConversationManager.shared.files.packagePath(for: id))
            let hold = change == .off ? Hold { $0.path.contains("/LocalData/Models/") } : Hold(at: device.placeAfterConversations)
            defer { hold.end() }
            let switching = Task { try await change.make(on: device) }
            try await hold.reached()
            let sandbox = device.sandbox
            let next = change == .off ? sandbox.directories.localData : sandbox.container.appendingPathComponent("FlowDown", isDirectory: true)
            // Not read: the queue is held.
            let copy = next.appendingPathComponent("Conversations/\(path)", isDirectory: true)
            try #require(FileManager.default.fileExists(atPath: copy.path), "control: it is in the next data area")
            ConversationManager.shared.deleteConversation(identifier: id)
            #expect(Array(ConversationManager.shared.conversations.value.keys) == [kept])

            let isSyncOn = SyncSettings.isSyncEnabled
            let places = [("closed-support", sandbox.directories.applicationSupport), ("closed-container", sandbox.container)]
            if isClosed {
                for (name, place) in places { try FileManager.default.copyItem(at: place, to: sandbox.folder.appendingPathComponent(name)) }
            }
            hold.end()
            _ = try await switching.value
            await device.settle()
            var failure: Error?
            if isClosed {
                await device.startAgain {
                    do {
                        for (name, place) in places {
                            try FileManager.default.removeItem(at: place)
                            try FileManager.default.copyItem(at: sandbox.folder.appendingPathComponent(name), to: place)
                        }
                        SyncSettings.setSyncEnabled(isSyncOn)
                    } catch { failure = error }
                }
            }
            if let failure { throw failure }
            try await Self.expectDeleted(id, kept: kept, on: device)
            await device.startAgain()
            try await Self.expectDeleted(id, kept: kept, on: device)
            // Turned off, the iCloud data still has it until sync is on again.
            if change == .off, !isClosed {
                _ = try await device.setSync(true)
                try await Self.expectDeleted(id, kept: kept, on: device)
            }
        }
    }

    @Test @MainActor
    func `a conversation deleted while the account changes stays deleted in its account, and the other one gets nothing of it`() async throws {
        try await Self.withDevice("deleted-other-account", before: .off) { device in
            let id = await Self.makeChat("Bread", on: device).id, kept = await Self.makeChat("Milk", on: device).id
            let hold = Hold { $0.path.contains("/containerB/") }
            defer { hold.end() }
            let switching = Task { try await device.changeAccount(container: device.containerB, token: DataAreaSandbox.tokenB) }
            try await hold.reached()
            ConversationManager.shared.deleteConversation(identifier: id)
            hold.end()
            let other = try await switching.value
            try #require(other.kind == .iCloud)
            #expect(DataAreaSandbox.snapshot(of: device.containerB).keys.filter { $0.contains(id) } == [])
            _ = try await device.changeAccount(container: device.sandbox.container, token: DataAreaSandbox.tokenA)
            try await Self.expectDeleted(id, kept: kept, on: device)
        }
    }

    @MainActor
    private static func expectDeleted(
        _ id: Conversation.ID, kept: Conversation.ID, on device: SyncedDevice, sourceLocation: SourceLocation = #_sourceLocation,
    ) async throws {
        await DataAreaSwitchCoordinator.shared.runSerializedOperation {}
        await device.settle()
        let area = try #require(FDConvDataArea.activeArea, sourceLocation: sourceLocation)
        #expect(Array(ConversationManager.shared.conversations.value.keys) == [kept], sourceLocation: sourceLocation)
        #expect(device.conversationIds(in: area) == [kept], sourceLocation: sourceLocation)
        let root = area.conversationsURL
        #expect(ConversationDeletion.marker(at: ConversationDeletion.markerURL(root: root, conversationId: id)) != nil, sourceLocation: sourceLocation)
        #expect(FDConvStore.pendingDeletions(in: FDConvStore.pendingDeletionsURL(root: root)).isEmpty, sourceLocation: sourceLocation)
    }

    /// The switch waits for a reply to stop, and the conversation opened meanwhile for the switch. It is new: its file is there, and
    /// iCloud has not listed it yet.
    @Test @MainActor
    func `what is changed in a conversation opened before the files are moved does not wait for the switch`() async throws {
        let makeScanner = ConversationManager.makePackageScanner
        defer { ConversationManager.makePackageScanner = makeScanner }
        ConversationManager.makePackageScanner = { area in
            if area.kind == .iCloud { ConversationIndexTests.FakeScanner() } else { LocalDirectoryPackageScanner(area: area) }
        }
        try await Self.withUnstoppableReply("changed-early", before: .off) { device, _, reply in
            let id = await Self.makeChat("Butter", on: device).id
            try #require(ConversationManager.shared.files.isMadeHere(id))
            ConversationSessionManager.shared.invalidateSession(for: id)
            await DataAreaQueue.drainAllQueues()
            let area = try #require(FDConvDataArea.activeArea)
            let package = try #require(FDConvStore.existingPackage(conversationId: id, root: area.conversationsURL))

            let switching = Task { try await device.setSync(false) }
            try await ConvTest.waitUntil(timeout: .seconds(30)) { DataAreaSwitchCoordinator.shared.isHoldingChats }
            try #require(ConversationSessionManager.shared.session(for: id).engine?.waitsForSwitch == true)
            ConversationManager.shared.editConversation(identifier: id) { $0.update(\.title, to: "Salted butter") }
            try #require(!ConversationManager.shared.isMovingConversationFiles, "control: before the files are moved")
            try? await ConvTest.waitUntil(timeout: .seconds(5)) { (try? ConversationInfo(contents: ConvArea.contents(package)).title) == "Salted butter" }
            let isOver = !DataAreaSwitchCoordinator.shared.isHoldingChats
            #expect(try !isOver && ConversationInfo(contents: ConvArea.contents(package)).title == "Salted butter")

            reply.door.open()
            let local = try await switching.value
            await device.settle()
            #expect(ConversationManager.shared.conversation(identifier: id)?.title == "Salted butter")
            let copy = try #require(FDConvStore.existingPackage(conversationId: id, root: local.conversationsURL))
            #expect(try ConversationInfo(contents: ConvArea.contents(copy)).title == "Salted butter")
        }
    }

    /// The person names it. A title the app made up arrives right after, too late.
    @MainActor
    private static func renameAndFavorite(_ id: Conversation.ID) {
        ConversationManager.shared.editConversation(identifier: id) {
            $0.update(\.title, to: "Rye bread")
            $0.update(\.shouldAutoRename, to: false)
            $0.update(\.isFavorite, to: true)
        }
        ConversationManager.shared.applyFallbackTitle("Question", to: id)
        ConversationManager.shared.applyMetadata(ConversationMetadata(title: "Baking", icon: nil), to: id, isAutomatic: true)
    }

    @MainActor
    private static func listAgain(on device: SyncedDevice) async throws {
        let reconciler = try #require(ConversationManager.shared.files.activeReconciler)
        _ = try await ConvTest.runOffMain { reconciler.reconcileNow() }
        await device.settle()
    }

    @Test @MainActor
    func `a conversation made while signing in is in iCloud with its first message`() async throws {
        try await Self.withDevice("made-meanwhile", before: .signIn) { device in
            let modelID = await Self.makeModel(on: device)
            _ = await Self.makeChat("Bread", on: device)
            try await Self.withoutRequests { _ in
                let hold = Hold(at: device.placeAfterConversations)
                defer { hold.end() }
                let switching = Task { try await Switch.signIn.make(on: device) }
                try await hold.reached()

                let made = ConversationManager.shared.createNewConversation {
                    $0.update(\.title, to: "Made meanwhile")
                    $0.update(\.shouldAutoRename, to: false)
                }
                let finished = ConvTest.Flag()
                Self.send("Hello", in: ConversationSessionManager.shared.session(for: made.id), modelID: modelID, finished: finished)
                try? await ConvTest.waitUntil(timeout: .seconds(2)) { finished.value }
                hold.end()
                let area = try await switching.value
                try #require(area.kind == .iCloud)
                try? await ConvTest.waitUntil(timeout: .seconds(30)) { finished.value }
                await device.settle()
                #expect(Self.messages(of: made.id, in: area) == ["Hello"])
                #expect(device.titlesInApp == ["Bread", "Made meanwhile"])
            }
        }
    }

    /// What the next launch puts in the composer.
    private final class StoredDrafts {
        @TypedStorage(key: "wiki.qaq.conversation.editor.objects", defaultValue: [:])
        var objects: [Conversation.ID: RichEditorView.Object]
    }

    /// The draft as it is on this device when the app is closed now, the text first.
    @MainActor
    static func stored(_ id: Conversation.ID) async -> [String] {
        await ConversationManager.shared.saveRichEditorObjectsNow()
        guard let draft = StoredDrafts().objects[id], !draft.hasEmptyContent else { return [] }
        return [draft.text] + draft.attachments.map(\.name)
    }

    /// Sent with the composer of a chat on the screen.
    @MainActor
    private static func withComposer(of id: Conversation.ID, modelID: ModelManager.ModelIdentifier, _ body: @MainActor (RichEditorView) async throws -> Void) async throws {
        let original = ModelManager.ModelIdentifier.defaultModelForConversation
        ModelManager.ModelIdentifier.defaultModelForConversation = modelID
        defer {
            ModelManager.ModelIdentifier.defaultModelForConversation = original
            ConversationManager.shared.setRichEditorObject(identifier: id, nil)
        }
        try await withAsyncWindow { _, controller in
            let chatView = ChatView()
            chatView.frame = controller.view.bounds
            controller.view.addSubview(chatView)
            chatView.use(conversation: id)
            try await body(chatView.editor)
        }
    }

    @MainActor
    private static func submit(_ text: String, attachments: [RichEditorView.Object.Attachment] = [], with editor: RichEditorView) async throws {
        editor.refill(withText: text, attachments: attachments)
        editor.publishNewEditorStatus()
        editor.submitValues()
        try await ConvTest.waitUntil(timeout: .seconds(10)) { !editor.hasUnsentContent && editor.isUserInteractionEnabled }
    }

    @Test(arguments: [Switch.on, .signIn]) @MainActor
    func `a message sent during a switch is in the composer again when the app is closed before it is over`(_ change: Switch) async throws {
        try await Self.withDevice("closed-meanwhile", before: change) { device in
            let modelID = await Self.makeModel(on: device)
            let id = await Self.makeChat("Bread", on: device).id
            try await Self.withoutRequests { runs in
                try await Self.withComposer(of: id, modelID: modelID) { editor in
                    let hold = Hold(at: device.placeAfterConversations)
                    defer { hold.end() }
                    let switching = Task { try await change.make(on: device) }
                    try await hold.reached()

                    let list = ConvTest.textAttachment()
                    try await Self.submit("Sent meanwhile", attachments: [list], with: editor)
                    #expect(await Self.stored(id) == ["Sent meanwhile", list.name])
                    #expect(ConversationManager.shared.getRichEditorObject(identifier: id)?.hasEmptyContent != false, "the composer itself is empty")
                    // Written since, and not sent.
                    editor.refill(withText: "And this", attachments: [])
                    editor.publishNewEditorStatus()
                    #expect(await Self.stored(id) == ["Sent meanwhile\n\nAnd this", list.name])

                    hold.end()
                    let area = try await switching.value
                    try? await ConvTest.waitUntil(timeout: .seconds(30)) { runs.all.count == 1 && ConversationSessionManager.shared.session(for: id).currentTask == nil }
                    await device.settle()
                    #expect(await Self.stored(id) == ["And this"], "the message was sent, and is not kept as well")
                    #expect(Self.messages(of: id, in: area).count { $0.contains("Sent meanwhile") } == 1)
                }
            }
        }
    }

    @Test @MainActor
    func `control, the draft of a message is gone once it is in its conversation, while the reply still runs`() async throws {
        try await Self.withDevice("sent-as-ever", before: .off) { device in
            let modelID = await Self.makeModel(on: device)
            let id = await Self.makeChat("Bread", on: device).id
            let area = try #require(FDConvDataArea.activeArea)
            let runAgent = FDConvSession.runAgent
            let isAnswered = ConvTest.Flag(), isAsked = ConvTest.Flag()
            defer { (FDConvSession.runAgent, isAnswered.value) = (runAgent, true) }
            FDConvSession.runAgent = { _ in
                isAsked.value = true
                while !isAnswered.value, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(20)) }
            }
            try await Self.withComposer(of: id, modelID: modelID) { editor in
                editor.refill(withText: "Sent as ever", attachments: [])
                editor.publishNewEditorStatus()
                #expect(await Self.stored(id) == ["Sent as ever"])
                try await Self.submit("Sent as ever", attachments: [ConvTest.textAttachment()], with: editor)
                try await ConvTest.waitUntil(timeout: .seconds(15)) { isAsked.value }
                #expect(await Self.stored(id) == [])
                isAnswered.value = true
                try await ConvTest.waitUntil(timeout: .seconds(15)) { ConversationSessionManager.shared.session(for: id).currentTask == nil }
                await device.settle()
                #expect(await Self.stored(id) == [])
                #expect(Self.messages(of: id, in: area).filter { $0.contains("Sent as ever") } == ["Sent as ever"])
            }
        }
    }

    /// The conversation stays in the iCloud of the account it is in, and the message is not lost.
    @Test @MainActor
    func `a message for a conversation of the account that was left is back in its composer`() async throws {
        try await Self.withDevice("other-account", before: .off) { device in
            let modelID = await Self.makeModel(on: device)
            let id = await Self.makeChat("Bread", on: device).id
            let left = try #require(FDConvDataArea.activeArea)
            try await Self.withoutRequests { runs in
                let other = device.containerB
                let hold = Hold { $0.path.contains("/containerB/") }
                defer { hold.end() }
                let switching = Task { try await device.changeAccount(container: other, token: DataAreaSandbox.tokenB) }
                try await hold.reached()

                let finished = ConvTest.Flag()
                Self.send("Sent meanwhile", in: ConversationSessionManager.shared.session(for: id), modelID: modelID, finished: finished)
                try? await ConvTest.waitUntil(timeout: .seconds(2)) { finished.value }
                hold.end()
                let area = try await switching.value
                try? await ConvTest.waitUntil(timeout: .seconds(30)) { finished.value }
                await device.settle()
                #expect(finished.value && runs.all.isEmpty)
                #expect(Self.messages(of: id, in: left) == ["Question", "Answer"])
                #expect(device.conversationIds(in: area) == [])
                try? await ConvTest.waitUntil { ConversationManager.shared.getRichEditorObject(identifier: id) != nil }
                #expect(ConversationManager.shared.getRichEditorObject(identifier: id)?.text == "Sent meanwhile")
                ConversationManager.shared.setRichEditorObject(identifier: id, nil)
            }
        }
    }

    /// Only the last of them is sent. `wasOpen`: in the conversation as it was open before the switch, not opened during it.
    @Test(arguments: [false, true]) @MainActor
    func `messages that another one followed during a switch are in the composer, before what is typed since`(wasOpen: Bool) async throws {
        try await Self.withDevice("followed-\(wasOpen)", before: .signIn) { device in
            let modelID = await Self.makeModel(on: device)
            let before = await Self.makeChat("Bread", on: device)
            let id = before.id
            try await Self.withoutRequests { runs in
                try await Self.withComposer(of: id, modelID: modelID) { editor in
                    let hold = Hold(at: device.placeAfterConversations)
                    defer { hold.end() }
                    let switching = Task { try await Switch.signIn.make(on: device) }
                    try await hold.reached()

                    let session = wasOpen ? before : ConversationSessionManager.shared.session(for: id)
                    let list = ConvTest.textAttachment(), finished = [ConvTest.Flag(), ConvTest.Flag(), ConvTest.Flag()]
                    Self.send("One", attachments: [list], in: session, modelID: modelID, finished: finished[0])
                    Self.send("Two", in: session, modelID: modelID, finished: finished[1])
                    Self.send("Three", in: session, modelID: modelID, finished: finished[2])
                    editor.refill(withText: "Four", attachments: [])
                    editor.publishNewEditorStatus()
                    try? await ConvTest.waitUntil(timeout: .seconds(2)) { finished[2].value }
                    #expect(await Self.stored(id) == ["One\n\nTwo\n\nThree\n\nFour", list.name])

                    hold.end()
                    let area = try await switching.value
                    try? await ConvTest.waitUntil(timeout: .seconds(30)) { finished.allSatisfy(\.value) }
                    await device.settle()
                    #expect(Self.messages(of: id, in: area) == ["Question", "Answer", "Three"])
                    #expect(runs.all.count == 1)
                    #expect(await Self.stored(id) == ["One\n\nTwo\n\nFour", list.name])
                    let shown = editor.collectObject()
                    #expect(shown.text == "One\n\nTwo\n\nFour")
                    #expect(shown.attachments.map(\.id) == [list.id])
                }
            }
        }
    }

    @Test(arguments: [false, true]) @MainActor
    func `messages for a conversation of the account that was left are in its composer, before what is typed since`(wasOpen: Bool) async throws {
        try await Self.withDevice("other-account-typed-\(wasOpen)", before: .off) { device in
            let modelID = await Self.makeModel(on: device)
            let before = await Self.makeChat("Bread", on: device)
            let id = before.id
            let left = try #require(FDConvDataArea.activeArea)
            try await Self.withoutRequests { runs in
                let other = device.containerB
                let hold = Hold { $0.path.contains("/containerB/") }
                defer { hold.end() }
                let switching = Task { try await device.changeAccount(container: other, token: DataAreaSandbox.tokenB) }
                try await hold.reached()

                let session = wasOpen ? before : ConversationSessionManager.shared.session(for: id)
                let finished = [ConvTest.Flag(), ConvTest.Flag()]
                Self.send("One", in: session, modelID: modelID, finished: finished[0])
                Self.send("Two", in: session, modelID: modelID, finished: finished[1])
                ConversationManager.shared.setRichEditorObject(identifier: id, .init(text: "Three"))
                defer { ConversationManager.shared.setRichEditorObject(identifier: id, nil) }
                try? await ConvTest.waitUntil(timeout: .seconds(2)) { finished[1].value }
                hold.end()
                let area = try await switching.value
                try? await ConvTest.waitUntil(timeout: .seconds(30)) { finished.allSatisfy(\.value) }
                await device.settle()
                #expect(finished.allSatisfy(\.value) && runs.all.isEmpty)
                #expect(Self.messages(of: id, in: left) == ["Question", "Answer"])
                #expect(device.conversationIds(in: area) == [])
                #expect(ConversationManager.shared.getRichEditorObject(identifier: id)?.text == "One\n\nTwo\n\nThree")
                #expect(await Self.stored(id) == ["One\n\nTwo\n\nThree"])
            }
        }
    }

    @Test @MainActor
    func `a message sent into an open conversation while signing in waits for a reply to stop is answered after the switch`() async throws {
        try await Self.withUnstoppableReply("open-meanwhile", before: .signIn) { device, busy, _ in
            let modelID = try #require(ModelManager.shared.cloudModels.value.first?.id)
            let session = await Self.makeChat("Milk", on: device)
            let runs = DataAreaNotes<String>()
            FDConvSession.runAgent = { _ in
                while DataAreaSwitchCoordinator.shared.isReplacingArea, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(20)) }
                runs.add(Task.isCancelled ? "cut off" : "answered")
            }
            let switching = Task { try await Switch.signIn.make(on: device) }
            try await ConvTest.waitUntil(timeout: .seconds(15)) { busy.currentTask?.isCancelled == true }

            let finished = ConvTest.Flag()
            Self.send("Sent meanwhile", in: session, modelID: modelID, finished: finished)
            let area = try await switching.value
            try? await ConvTest.waitUntil(timeout: .seconds(30)) { finished.value }
            await device.settle()
            #expect(Self.messages(of: session.id, in: area) == ["Question", "Answer", "Sent meanwhile"])
            #expect(runs.all == ["answered"])
        }
    }

    @Test @MainActor
    func `a conversation opened while sync is turned off shows its messages, and what is done to them is done after the switch`() async throws {
        try await Self.withDevice("read-meanwhile", before: .off) { device in
            let id = await Self.makeChat("Bread", on: device).id
            let iCloud = try #require(FDConvDataArea.activeArea)
            let file = try ConversationPackage.jsonlURL(package: #require(FDConvStore.existingPackage(conversationId: id, root: iCloud.conversationsURL)))
            let written = try Data(contentsOf: file)
            let hold = Hold { $0.path.contains("/LocalData/Conversations/") }
            defer { hold.end() }
            let switching = Task { try await Switch.off.make(on: device) }
            try await hold.reached()

            let session = ConversationSessionManager.shared.session(for: id)
            try? await ConvTest.waitUntil { Self.shown(session) == ["Question", "Answer"] }
            try #require(Self.shown(session) == ["Question", "Answer"])
            #expect(session.engine?.isOpening == true)
            let question = try #require(session.messages.first { $0.role == .user }), answer = try #require(session.messages.first { $0.role == .assistant })
            session.update(messageIdentifier: answer.objectId, content: "Answer, edited")
            session.delete(messageIdentifier: question.objectId)
            #expect(DataAreaSwitchCoordinator.shared.isReplacingArea)
            #expect(try Data(contentsOf: file) == written)
            hold.end()
            let area = try await switching.value
            try #require(area.kind == .local)
            await session.waitUntilOpen()
            #expect(Self.shown(session) == ["Answer, edited"])
            await device.settle()
            #expect(Self.messages(of: id, in: area) == ["Answer"], "an edit is a line of its own")
            #expect(Self.messages(of: id, in: iCloud) == ["Question", "Answer"])
        }
    }

    @Test(arguments: [Switch.on, .signIn]) @MainActor
    func `what Shortcuts write while the conversations are moved into iCloud is there`(_ change: Switch) async throws {
        try await Self.withDevice("shortcuts", before: change) { device in
            let modelID = await Self.makeModel(on: device)
            let id = await Self.makeChat("Bread", on: device).id
            let local = try #require(FDConvDataArea.activeArea)
            let conversation = try #require(ConversationManager.shared.conversation(identifier: id))
            // One was asked before the switch and is answered after it.
            let asked = ConvTest.Flag()
            let answer = Door()
            let dependencies = STTest.dependencies(defaultModelID: modelID) { _, _, _, _ in
                asked.value = true
                await answer.pass()
                return makeResponseStream([.text("From the model")])
            }
            try await STTest.withDependencies(dependencies) {
                let hold = Hold(at: device.placeAfterConversations)
                defer {
                    hold.end()
                    answer.open()
                }
                let continuing = Task {
                    try await STTest.make(ContinueConversationIntent()) {
                        $0.conversation = .init(conversation: conversation)
                        $0.message = "Follow-up"
                    }.perform().value
                }
                try await ConvTest.waitUntil(timeout: .seconds(30)) { asked.value }
                let switching = Task { try await change.make(on: device) }
                try await hold.reached()
                let isSaved = ConvTest.Flag()
                let saving = Task { @MainActor in
                    defer { isSaved.value = true }
                    return await InferenceIntentHandler.persistQuickReplyConversation(
                        modelIdentifier: modelID, userMessage: "Quick question", attachments: [], response: "Quick answer", reasoning: "", date: Date(),
                        titleSource: "Quick question",
                    ).id
                }
                try? await ConvTest.waitUntil(timeout: .seconds(2)) { isSaved.value }
                hold.end()
                let area = try await switching.value
                try #require(area.kind == .iCloud)
                answer.open()
                #expect(try await continuing.value == "From the model")
                let saved = await saving.value
                await device.settle()
                #expect(Self.messages(of: id, in: area) == ["Question", "Answer", "Follow-up", "From the model"])
                #expect(Self.messages(of: saved, in: area) == ["Quick question", "Quick answer"])
                #expect(device.titlesInApp.count == 2)
                #expect(device.conversationIds(in: local) == [])
            }
        }
    }

    // MARK: Helpers

    @MainActor
    private static func withDevice(_ label: String, before change: Switch, _ body: @MainActor (SyncedDevice) async throws -> Void) async throws {
        try await SyncedDevice.with("\(label)-\(change)") { device in
            let probe = DataAreaFiles.accessProbe
            defer { DataAreaFiles.accessProbe = probe }
            if change == .on { SyncSettings.setSyncEnabled(false) }
            if change == .signIn { device.account.withLock { $0 = .init(container: nil, token: nil) } }
            let area = try await device.launch()
            try #require(area.kind == (change == .off ? .iCloud : .local))
            try await body(device)
        }
    }

    @MainActor
    private static func makeModel(on device: SyncedDevice) async -> ModelManager.ModelIdentifier {
        let model = CloudModel(
            deviceId: Storage.deviceId, model_identifier: "gpt-4.1", endpoint: KWWKParity.endpoint, token: KWWKParity.token, context: .medium_64k,
            capabilities: [.tool], response_format: .chatCompletions,
        )
        ModelManager.shared.insertCloudModel(model)
        await SmallFilesCoordinator.shared.waitForPendingWrites()
        await device.settle()
        return model.id
    }

    @MainActor
    private static func makeChat(_ title: String, on device: SyncedDevice) async -> ConversationSession {
        let id = ConversationManager.shared.createNewConversation {
            $0.update(\.title, to: title)
            $0.update(\.shouldAutoRename, to: false)
        }.id
        let session = ConversationSessionManager.shared.session(for: id)
        await session.waitUntilOpen()
        say(["Question", "Answer"], in: session)
        await device.settle()
        return session
    }

    /// In turn, the person first.
    @MainActor
    private static func say(_ texts: [String], in session: ConversationSession) {
        for (index, text) in texts.enumerated() {
            ConvTest.append(session, index.isMultiple(of: 2) ? .user : .assistant, text)
            session.save()
            session.notifyMessagesDidChange()
        }
    }

    @MainActor
    private static func send(
        _ text: String, attachments: [RichEditorView.Object.Attachment] = [], in session: ConversationSession, modelID: ModelManager.ModelIdentifier,
        finished: ConvTest.Flag,
    ) {
        session.doInfere(modelID: modelID, inputObject: .init(text: text, attachments: attachments, options: [.tools: .bool(false)])) { finished.value = true }
    }

    /// Every reply is empty, without a request.
    @MainActor
    private static func withoutRequests(_ body: @MainActor (DataAreaNotes<Bool>) async throws -> Void) async throws {
        let runs = DataAreaNotes<Bool>()
        let runAgent = FDConvSession.runAgent
        defer { FDConvSession.runAgent = runAgent }
        FDConvSession.runAgent = { _ in runs.add(true) }
        try await body(runs)
    }

    /// The messages on the screen, without the notice that something is not saved.
    @MainActor
    private static func shown(_ session: ConversationSession) -> [String] {
        session.messages.filter { [.user, .assistant].contains($0.role) && ReplyErrorDocument.description(in: $0.document) == nil }.map(\.document)
    }

    private static func messages(of id: Conversation.ID, in area: any DataArea) -> [String] {
        guard let package = FDConvStore.existingPackage(conversationId: id, root: area.conversationsURL),
              let data = try? Data(contentsOf: ConversationPackage.jsonlURL(package: package))
        else { return [] }
        return ConversationFileContents.parse(data).lines.compactMap { line in
            guard !line.isErased, let entry = try? line.entry() else { return nil }
            return switch entry.body {
            case let .message(.user(user)): FDConvDisplayRows.texts(user.content.blocks)
            case let .message(.assistant(reply)): FDConvDisplayRows.texts(reply.content)
            default: nil
            }
        }
    }

    /// Holds whoever passes until it is opened, also when that is cancelled.
    private final class Door: @unchecked Sendable {
        private let lock = NSLock()
        private var isOpen = false
        private var waiting: [CheckedContinuation<Void, Never>] = []

        func pass() async {
            await withCheckedContinuation { continuation in
                let passes = lock.withLock { () -> Bool in
                    if !isOpen { waiting.append(continuation) }
                    return isOpen
                }
                if passes { continuation.resume() }
            }
        }

        func open() {
            let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                isOpen = true
                defer { self.waiting = [] }
                return self.waiting
            }
            for continuation in waiting { continuation.resume() }
        }
    }
}

/// Holds the switch at the first file access `place` names, until `end()`.
private final class Hold: @unchecked Sendable {
    private let isReached = OSAllocatedUnfairLock(initialState: false)
    private let goOn = DispatchSemaphore(value: 0)

    init(at place: @escaping @Sendable (URL) -> Bool) {
        DataAreaFiles.accessProbe = { [isReached, goOn] url in
            guard place(url) else { return }
            let isFirst = isReached.withLock { reached in
                defer { reached = true }
                return !reached
            }
            if isFirst { _ = goOn.wait(timeout: .now() + 60) }
        }
    }

    @MainActor
    func reached() async throws {
        try await ConvTest.waitUntil(timeout: .seconds(30)) { self.isReached.withLock { $0 } }
    }

    func end() {
        DataAreaFiles.accessProbe = nil
        goOn.signal()
    }
}

private extension SyncedDevice {
    /// Of what is moved into iCloud: the conversations had their turn, the models have not.
    var placeAfterConversations: @Sendable (URL) -> Bool {
        let record = ICloudMoveStore.fileURL(in: sandbox.directories.local)
        return { $0.path.contains("/Models/") && FileManager.default.fileExists(atPath: record.path) }
    }
}
