@testable import ChatClientKit
@preconcurrency @testable import FlowDown
import Foundation
import KWWKAgent
import KWWKAI
@testable import Storage
import Testing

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
    private static func send(_ text: String, in session: ConversationSession, modelID: ModelManager.ModelIdentifier, finished: ConvTest.Flag) {
        session.doInfere(modelID: modelID, inputObject: .init(text: text, options: [.tools: .bool(false)])) { finished.value = true }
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
