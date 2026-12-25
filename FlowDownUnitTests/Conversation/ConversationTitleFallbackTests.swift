@testable import ChatClientKit
@preconcurrency @testable import FlowDown
import Foundation
@testable import Storage
import Testing

@Suite(.serialized, .globalAppState)
struct ConversationTitleFallbackTests {
    private static let fallbackTitleCases: [(input: String, expected: String?)] = {
        let a49 = String(repeating: "a", count: 49)
        let a50 = String(repeating: "a", count: 50)
        let a51 = String(repeating: "a", count: 51)
        let spacedWords = Array(repeating: "abcd", count: 10).joined(separator: "     ")
        let collapsedWords = Array(repeating: "abcd", count: 10).joined(separator: " ")
        let family60 = String(repeating: "👨‍👩‍👧‍👦", count: 60)
        let family50 = String(repeating: "👨‍👩‍👧‍👦", count: 50)
        let flag50 = String(repeating: "🇯🇵", count: 50)
        let chinese = String(repeating: "京都旅行计划", count: 10)
        let chinese50 = String(chinese.prefix(50))
        return [
            ("Plan a trip to Kyoto", "Plan a trip to Kyoto"),
            ("  Plan a\n\n  trip\tto \r\n  Kyoto \n", "Plan a trip to Kyoto"),
            ("Plan a three-day trip to Kyoto in spring with temples, gardens and food", "Plan a three-day trip to Kyoto in spring with temp…"),
            (a50, a50),
            (a51, "\(a50)…"),
            (spacedWords, collapsedWords),
            ("\(a49) tail", "\(a49)…"),
            (family60, "\(family50)…"),
            (flag50, flag50),
            (chinese, "\(chinese50)…"),
            ("東京の天気は？", "東京の天気は？"),
            ("", nil),
            (" \n\t \r\n ", nil),
        ]
    }()

    @Test(arguments: Self.fallbackTitleCases)
    func `fallback title normalizes whitespace truncates and counts grapheme clusters`(sample: (input: String, expected: String?)) {
        #expect(ConversationFallbackTitle.make(from: sample.input) == sample.expected)
    }

    @Test
    func `fallback title length limits and boundary counts hold`() throws {
        let longTitle = try #require(ConversationFallbackTitle.make(from: "Plan a three-day trip to Kyoto in spring with temples, gardens and food"))
        #expect(longTitle.count == ConversationFallbackTitle.lengthLimit + 1 && Array(repeating: "abcd", count: 10).joined(separator: " ").count == 49 && "👨‍👩‍👧‍👦".count == 1)
        #expect(ConversationFallbackTitle.lengthLimit == 50 && ConversationMetadataToolCall.titleLengthLimit == 32)
    }

    @Test(arguments: [
        (String(localized: "Conversation"), true), ("Conversation", true), ("对话", true), ("Unterhaltung", true),
        ("", true), ("  ", true), ("My trip", false),
    ])
    func `default name is recognized in every language and when blank`(title: String, expected: Bool) {
        #expect(ConversationFallbackTitle.isDefault(title) == expected)
    }

    @Test(arguments: [
        (String(localized: "Attached \(3) Documents"), true), ("Attached 12 Documents", true),
        ("Attached many Documents", false), ("Attached  Documents", false), ("Plan a trip", false),
    ])
    func `attachment caption is recognized`(text: String, expected: Bool) {
        #expect(ConversationFallbackTitle.isAttachmentCaption(text) == expected)
    }

    @Test @MainActor
    func `first send applies fallback immediately and replaces only when auto rename succeeds`() async throws {
        try await withAppleIntelligence { id, session, modelID in
            let (reply, continuation) = AsyncStream<ChatResponseChunk>.makeStream()
            let service = ChatServiceSpy(chatHandler: { _ in Self.metadataResponse("Kyoto Spring Trip") }, streamHandler: { _ in AnyAsyncSequence(reply) })
            try await ConvTest.withChatService(service) {
                let finished = ConvTest.Flag()
                session.doInfere(modelID: modelID, inputObject: .init(text: "Plan a three-day trip\nto Kyoto in spring")) { finished.value = true }
                try await ConvTest.waitUntil { Self.conversation(id)?.title == "Plan a three-day trip to Kyoto in spring" }
                #expect(!finished.value && Self.conversation(id)?.shouldAutoRename == true)
                continuation.yield(.text("Day one: Fushimi Inari."))
                continuation.finish()
                try await ConvTest.waitUntil(timeout: .seconds(15)) { finished.value }
                try expectState(id, title: "Kyoto Spring Trip", autoRename: false, hasIcon: true)
            }
        }
        try await withConversation(shouldAutoRename: false) { id, session in
            try await ConvTest.withChatService(ConvTest.streamingSpy([.text("Sure.")])) {
                let finished = ConvTest.Flag()
                session.doInfere(modelID: Self.noToolsModel, inputObject: .init(text: "Compare two rice cookers")) { finished.value = true }
                try await ConvTest.waitUntil(timeout: .seconds(15)) { finished.value }
                try expectState(id, title: "Compare two rice cookers", autoRename: false)
            }
        }
    }

    @Test @MainActor
    func `title generation outcomes for tool and non-tool models`() async throws {
        try await withConversation { id, session in
            ConvTest.append(session, .user, "Plan a three-day trip\nto Kyoto in spring with temples, gardens and food")
            ConvTest.append(session, .assistant, "Day one: Fushimi Inari.")
            ConvTest.append(session, .user, "Add a day in Nara")
            ConvTest.append(session, .assistant, "Day four: Nara Park.")
            await session.updateTitleAndIcon()
            try expectState(id, title: "Plan a three-day trip to Kyoto in spring with temp…", autoRename: false, hasIcon: false)
        }
        try await withAppleIntelligence { id, session, _ in
            ConvTest.append(session, .user, "Compare two rice cookers")
            session.applyFallbackTitleIfNeeded()
            ConvTest.append(session, .assistant, "Here is a comparison.")
            let service = ChatServiceSpy()
            try await ConvTest.withChatService(service) { await session.updateTitleAndIcon() }
            #expect(service.receivedBodies.count == 1)
            try expectState(id, title: "Compare two rice cookers", autoRename: false)
        }
        try await withAppleIntelligence { id, session, _ in
            ConvTest.append(session, .user, "Compare two rice cookers")
            session.applyFallbackTitleIfNeeded()
            try expectState(id, title: "Compare two rice cookers", autoRename: true)
            ConvTest.append(session, .assistant, "Here is a comparison.")
            try await ConvTest.withChatService(ChatServiceSpy(chatHandler: { _ in Self.metadataResponse("Rice Cooker Comparison") })) {
                await session.updateTitleAndIcon()
            }
            try expectState(id, title: "Rice Cooker Comparison", autoRename: false)
            session.applyFallbackTitleIfNeeded()
            #expect(Self.conversation(id)?.title == "Rice Cooker Comparison")
        }
    }

    @Test @MainActor
    func `attachments only and assistant-only conversations keep default name until user text arrives`() async throws {
        try await withConversation { id, session in
            let attachmentOnly = ConvTest.append(session, .user, String(localized: "Attached \(1) Documents"))
            session.addAttachments([ConvTest.textAttachment()], to: attachmentOnly)
            let holder = ConvTest.append(session, .user, "Received an image")
            session.markAsAttachmentHolder(holder)
            ConvTest.append(session, .assistant, "A note about cats.")
            session.applyFallbackTitleIfNeeded()
            await session.updateTitleAndIcon()
            try expectState(id, title: Self.defaultTitle, autoRename: true)

            ConvTest.append(session, .user, "What breed is it?")
            session.applyFallbackTitleIfNeeded()
            #expect(Self.conversation(id)?.title == "What breed is it?")
            ConvTest.append(session, .assistant, "A Maine Coon.")
            await session.updateTitleAndIcon()
            try expectState(id, title: "What breed is it?", autoRename: false)
        }
        try await withConversation { id, session in
            ConvTest.append(session, .assistant, "Welcome.")
            session.applyFallbackTitleIfNeeded()
            await session.updateTitleAndIcon()
            #expect(Self.conversation(id)?.title == Self.defaultTitle)
        }
    }

    @Test @MainActor
    func `stuck default name takes first message and explicit titles are never overwritten`() async throws {
        try await withConversation(shouldAutoRename: false) { id, session in
            ConvTest.append(session, .user, "Explain\nmonads   simply")
            ConvTest.append(session, .assistant, "A monad is…")
            session.save()
            session.applyFallbackTitleIfNeeded()
            try expectState(id, title: "Explain monads simply", autoRename: false)
        }
        try await withAppleIntelligence { id, session, _ in
            ConvTest.append(session, .user, "Plan a trip")
            session.applyFallbackTitleIfNeeded()
            #expect(Self.conversation(id)?.title == "Plan a trip")
            ConvTest.append(session, .assistant, "Sure.")
            rename(id, to: "My trip")
            try await ConvTest.withChatService(ChatServiceSpy(chatHandler: { _ in Self.metadataResponse("Trip Planning") })) {
                await session.updateTitleAndIcon()
            }
            ConvTest.append(session, .user, "Add a day")
            session.applyFallbackTitleIfNeeded()
            try expectState(id, title: "My trip", autoRename: false)
        }
        try await withConversation { id, session in
            ConvTest.append(session, .user, "Plan a trip")
            ConvTest.append(session, .assistant, "Sure.")
            rename(id, to: "My trip")
            await session.updateTitleAndIcon()
            #expect(Self.conversation(id)?.title == "My trip")
        }
        try await withConversation { id, session in
            ConvTest.append(session, .user, "Plan a trip")
            session.applyFallbackTitleIfNeeded()
            ConversationManager.shared.applyMetadata(ConversationMetadata(title: "Trip Planning", icon: nil), to: id, isAutomatic: false)
            session.applyFallbackTitleIfNeeded()
            try expectState(id, title: "Trip Planning", autoRename: false)
        }
    }

    enum Source: CaseIterable, Sendable {
        /// The app makes the title up.
        case firstMessage, model
        /// The person asks for it.
        case askedFor
    }

    /// Another device names the conversation, without having what this one writes. The title comes a moment later here.
    @Test(arguments: Source.allCases) @MainActor
    func `a title and an icon chosen on another device stay when the app makes them up here`(_ source: Source) async throws {
        try await SyncedDevice.with("made-up-\(source)") { device in
            let area = try await device.launch()
            let manager = ConversationManager.shared
            let id = manager.createNewConversation { _ in }.id
            let session = ConversationSessionManager.shared.session(for: id)
            await session.waitUntilOpen()
            ConvTest.append(session, .user, "Plan a trip")
            session.save()
            if source != .firstMessage { session.applyFallbackTitleIfNeeded() }
            await device.settle()

            let package = try #require(FDConvStore.existingPackage(conversationId: id, root: area.conversationsURL))
            let jsonl = ConversationPackage.jsonlURL(package: package)
            let otherRoot = device.sandbox.folder.appendingPathComponent("other", isDirectory: true)
            let there = otherRoot.appendingPathComponent(package.lastPathComponent, isDirectory: true)
            try ConversationPackage.write(jsonl: Data(contentsOf: jsonl), attachments: [:], to: there)
            let creation = try #require(manager.conversation(identifier: id)?.creation)
            let other = try FDConvStore.open(conversationId: id, creation: creation, root: otherRoot, packageOverride: there)
            try other.describe(ConversationInfo(title: "Kyoto", icon: .emoji("⛩️"), autoRename: false))
            try other.synchronize()
            let chosenAt = try #require(other.contents.lines.compactMap(\.timestampMilliseconds).max())
            other.close()
            try await ConvTest.waitUntil { ConversationTimestamp.milliseconds(of: Date()) > chosenAt + 1 }

            if source == .firstMessage {
                session.applyFallbackTitleIfNeeded()
            } else {
                manager.applyMetadata(ConversationMetadata(title: "Trip Planning", icon: "🗾"), to: id, isAutomatic: source == .model)
            }
            await device.settle()
            let here = source == .firstMessage ? "Plan a trip" : "Trip Planning"
            #expect(manager.conversation(identifier: id)?.title == here)
            #expect(try ConversationInfo(contents: ConvArea.contents(package)).title == here)

            // The other way round: it is in the file already, and the list does not know it yet.
            let madeUp = ConversationInfo(title: "Trip Planning", icon: .emoji("🗾"), autoRename: false)
            let error = await withCheckedContinuation { continuation in
                FDConvStore.describe(
                    madeUp, conversationId: id, creation: creation, packagePath: there.lastPathComponent, root: otherRoot, isAutomatic: true,
                ) { continuation.resume(returning: $0) }
            }
            #expect(error == nil)
            #expect(try ConversationInfo(contents: ConvArea.contents(there)).title == "Kyoto")

            let files = try [jsonl, ConversationPackage.jsonlURL(package: there)].map { try Data(contentsOf: $0) }
            for merged in try [ConversationMerge.merge(files), ConversationMerge.merge(files.reversed())] {
                let info = ConversationInfo(contents: merged.contents)
                #expect(info.title == (source == .askedFor ? here : "Kyoto"))
                #expect(info.icon == .emoji(source == .askedFor ? "🗾" : "⛩️"))
                #expect(info.autoRename == false)
            }
        }
    }

    /// The converter writes the title of every conversation, also the default one.
    @Test(arguments: ["Conversation", "对话", ""]) @MainActor
    func `a conversation of 5.x that still has the default name takes its first message and keeps it`(_ name: String) async throws {
        let id = DataAreaFixtures.newId()
        try await SyncedDevice.with("default-name", oldDatabase: { seeder in
            _ = try seeder.conversationMake {
                $0.update(\.objectId, to: id)
                $0.update(\.title, to: name)
                $0.update(\.shouldAutoRename, to: false)
                $0.update(\.creation, to: OldAppData.date)
            }
            _ = try seeder.makeMessage(with: id) {
                $0.update(\.role, to: .user)
                $0.update(\.document, to: "Plan a trip")
                $0.update(\.creation, to: OldAppData.date.addingTimeInterval(1))
            }
        }) { device in
            let area = try await device.launch()
            let package = try #require(FDConvStore.existingPackage(conversationId: id, root: area.conversationsURL))
            let converted = try ConversationInfo(contents: ConvArea.contents(package))
            try #require(converted.title == name && converted.autoRename == false)
            let session = ConversationSessionManager.shared.session(for: id)
            await session.waitUntilOpen()
            session.applyFallbackTitleIfNeeded()
            await device.settle()
            #expect(try ConversationInfo(contents: ConvArea.contents(package)).title == "Plan a trip")
            #expect(Self.conversation(id)?.title == "Plan a trip")
            await device.startAgain()
            #expect(Self.conversation(id)?.title == "Plan a trip")
        }
    }

    /// Another device named the conversation. That is in the file, and the list does not know it yet.
    @Test(arguments: [false, true]) @MainActor
    func `a title the app makes up is not shown when it is not written`(_ isBeingOpened: Bool) async throws {
        try await Self.withStoredChat("made-up-unwritten") { device, id, package in
            let jsonl = ConversationPackage.jsonlURL(package: package)
            let line = try #require(ConvArea.contents(package).lines.last?.id), now = ConversationTimestamp.milliseconds(of: Date())
            var file = try ConversationFileWriter.appending(DataAreaFixtures.entry("Kyoto", parent: line, ms: now), to: Data(contentsOf: jsonl))
            let meta = try #require(ConversationInfo(autoRename: false).records(parentId: line).first)
            file = try ConversationFileWriter.appending(
                ConversationEntry(id: meta.id, parentId: line, timestamp: ConversationTimestamp.string(milliseconds: now), body: meta.body), to: file,
            )
            try file.write(to: jsonl)
            let session = isBeingOpened ? ConversationSessionManager.shared.session(for: id) : nil
            try #require(session?.engine?.isOpening != false && Self.conversation(id)?.title == Self.defaultTitle)
            ConversationManager.shared.applyFallbackTitle("Plan a trip", to: id)
            await session?.waitUntilOpen()
            await Self.settleEdits(on: device)
            #expect(try ConversationInfo(contents: ConvArea.contents(package)).title == "Kyoto")
            #expect(Self.conversation(id)?.title == "Kyoto")
        }
    }

    enum OtherTitle: CaseIterable, Sendable {
        /// Chosen after the one here, and arrives before that is written.
        case later
        /// It was here before, from a device whose clock is ahead.
        case fromFuture
    }

    /// The file is busy when the title is chosen, with a session that is about to open it or without one.
    @Test(arguments: OtherTitle.allCases, [false, true]) @MainActor
    func `a title that waited for the file does not replace one that was chosen later on another device`(_ other: OtherTitle, isBeingOpened: Bool) async throws {
        try await Self.withStoredChat("waited-\(other)") { device, id, package in
            let jsonl = ConversationPackage.jsonlURL(package: package)
            let now = { ConversationTimestamp.milliseconds(of: Date()) }
            let isFree = DispatchSemaphore(value: 0)
            defer { isFree.signal() }
            DataAreaQueue.conversation(id).enqueue { _ = isFree.wait(timeout: .now() + 60) }
            let session = isBeingOpened ? ConversationSessionManager.shared.session(for: id) : nil
            let changedAt = now()
            if other == .later { rename(id, to: "Here") }
            try await ConvTest.waitUntil { now() > changedAt + 300 }
            let otherAt = other == .later ? now() : now() + 3_600_000
            let line = try #require(ConvArea.contents(package).lines.last?.id)
            try ConversationFileWriter.appending(DataAreaFixtures.entry("There", parent: line, ms: otherAt), to: Data(contentsOf: jsonl)).write(to: jsonl)
            if other == .fromFuture { rename(id, to: "Here") }
            isFree.signal()
            await session?.waitUntilOpen()
            await Self.settleEdits(on: device)
            let title = other == .later ? "There" : "Here"
            #expect(try ConversationInfo(contents: ConvArea.contents(package)).title == title)
            await device.startAgain()
            #expect(Self.conversation(id)?.title == title)
        }
    }

    @Test @MainActor
    func `a copy that is renamed while it is made keeps that title`() async throws {
        try await Self.withStoredChat("copy-renamed") { device, id, _ in
            let isFree = DispatchSemaphore(value: 0)
            defer { isFree.signal() }
            DataAreaQueue.conversation(id).enqueue { _ = isFree.wait(timeout: .now() + 60) }
            let copy = try #require(ConversationManager.shared.duplicateConversation(identifier: id))
            rename(copy, to: "Mine")
            let renamedAt = ConversationTimestamp.milliseconds(of: Date())
            try await ConvTest.waitUntil { ConversationTimestamp.milliseconds(of: Date()) > renamedAt + 300 }
            isFree.signal()
            await Self.settleEdits(on: device)
            let area = try #require(FDConvDataArea.activeArea)
            let package = try #require(FDConvStore.existingPackage(conversationId: copy, root: area.conversationsURL))
            #expect(try ConversationInfo(contents: ConvArea.contents(package)).title == "Mine")
            #expect(Self.conversation(copy)?.title == "Mine")
        }
    }

    /// Without a session an edit is queued twice: the first time only looks whether the conversation has its file.
    @MainActor
    private static func settleEdits(on device: SyncedDevice) async {
        for _ in 0 ..< 2 { await device.settle() }
    }

    /// A conversation with the default title, its file written and nothing open.
    @MainActor
    private static func withStoredChat(_ label: String, _ body: @MainActor (_ device: SyncedDevice, _ id: Conversation.ID, _ package: URL) async throws -> Void) async throws {
        try await SyncedDevice.with(label) { device in
            let area = try await device.launch()
            let id = ConversationManager.shared.createNewConversation { $0.update(\.isFavorite, to: true) }.id
            await device.settle()
            ConversationSessionManager.shared.invalidateSession(for: id)
            try await body(device, id, #require(FDConvStore.existingPackage(conversationId: id, root: area.conversationsURL)))
        }
    }

    private static let noToolsModel = "unit-test-model-without-tools"
    private static var defaultTitle: String { String(localized: "Conversation") }
    private static func conversation(_ id: Conversation.ID) -> Conversation? { ConversationManager.shared.conversation(identifier: id) }
    private static func metadataResponse(_ title: String) -> ChatResponse {
        ChatResponse(reasoning: "", text: "", images: [], tools: [ToolRequest(name: ConversationMetadataToolCall.name, args: #"{"title":"\#(title)","icon":"🗾"}"#)])
    }

    private func expectState(_ id: Conversation.ID, title: String, autoRename: Bool, hasIcon: Bool? = nil) throws {
        let conversation = try #require(Self.conversation(id))
        #expect(conversation.title == title && conversation.shouldAutoRename == autoRename)
        if let hasIcon { #expect(!conversation.icon.isEmpty == hasIcon) }
    }

    @MainActor
    private func rename(_ id: Conversation.ID, to title: String) {
        ConversationManager.shared.editConversation(identifier: id) {
            $0.update(\.title, to: title)
            $0.update(\.shouldAutoRename, to: false)
        }
    }

    @MainActor
    private func withConversation(modelID: ModelManager.ModelIdentifier = noToolsModel, shouldAutoRename: Bool = true, _ body: @MainActor (Conversation.ID, ConversationSession) async throws -> Void) async throws {
        try await ConvTest.withSession(title: Self.defaultTitle, modelID: modelID, shouldAutoRename: shouldAutoRename, scanAll: true, setChatModel: true) { try await body($0.id, $1) }
    }

    @MainActor
    private func withAppleIntelligence(_ body: @MainActor (Conversation.ID, ConversationSession, ModelManager.ModelIdentifier) async throws -> Void) async throws {
        guard #available(iOS 26.0, macCatalyst 26.0, *) else { return }
        let modelID = AppleIntelligenceModel.shared.modelIdentifier
        try await withConversation(modelID: modelID) { try await body($0, $1, modelID) }
    }
}
