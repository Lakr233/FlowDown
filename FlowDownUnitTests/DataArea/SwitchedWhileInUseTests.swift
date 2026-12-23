@preconcurrency @testable import FlowDown
import Foundation
@testable import Storage
import Testing

/// The data area is switched while conversations are in use: the iCloud Sync switch, and signing in to iCloud with it on.
@Suite(.serialized, .globalAppState)
struct SwitchedWhileInUseTests {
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
}
