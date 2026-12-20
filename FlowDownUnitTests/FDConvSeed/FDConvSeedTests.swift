import Combine
@preconcurrency @testable import FlowDown
import Foundation
@testable import Storage
import class Storage.Attachment
import Testing
import UIKit

/// fd6-seed: writes legacy FlowDown databases for the FlowDown 6 converter. Off unless `FLOWDOWN_ENABLE_FDSEED=1` or
/// /tmp/fdseed/fdseed_enabled is present, with the scripted server's endpoint in /tmp/fdseed/fdseed.endpoint
/// (airbuild script `fdseed`). The output lands in /tmp/fdseed-out/{seed,large}/: database.db and manifest.json.
/// The fixture tests generate the seed database themselves when there is no copy on disk (`FDSeedGenerated`).
@Suite(.serialized, .globalAppState)
struct FDConvSeedTests {
    /// Drives the real conversation pipeline against the scripted server, one conversation per scenario, adds the
    /// shapes the pipeline no longer writes through Storage, and exports only the rows this run created.
    @Test(.enabled(if: FDSeedEnvironment.isEnabled))
    @MainActor
    func `seed database covers every legacy shape`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        let endpoint = try #require(FDSeedEnvironment.endpoint())
        let seed = try FDSeedPipeline(endpoint: endpoint)
        seed.setUp()
        defer { seed.tearDown() }
        try await seed.run()
        let result = try await seed.export()
        #expect(result.integrity == "ok")
        #expect(result.missing.isEmpty, "coverage items missing from the seed database: \(result.missing)")
        for entry in seed.entries {
            #expect(result.exportedIDs.contains(entry.id), "conversation of \(entry.scenario) is not in the export")
        }
    }
}

// MARK: - Pipeline run

@MainActor
final class FDSeedPipeline {
    struct Entry {
        let scenario: String
        let id: Conversation.ID
        /// pipeline: ConversationSession and the scripted server; app-api: an app entry point with no model call
        /// (template, compress, duplicate, Shortcuts); app-launch: made when the test host started; storage: written row by row.
        let writer: String
        var modelId: String = ""
        var sourceCommits: [String] = []
        var notes: [String] = []
    }

    enum Approval { case approve, deny, cancel }

    struct Models {
        let chat: ModelManager.ModelIdentifier
        let textOnly: ModelManager.ModelIdentifier
        let small: ModelManager.ModelIdentifier
        let reasoner: ModelManager.ModelIdentifier
        let chatAlt: ModelManager.ModelIdentifier
    }

    struct ExportResult {
        let file: URL
        let integrity: String
        let missing: [String]
        let exportedIDs: Set<String>
    }

    /// Not a real key: the scripted server ignores it.
    static let token = "fdseed-local-token"

    let endpoint: String
    /// What answered the model requests, for the manifest.
    var server = "Resources/DevKit/scripts/fdconv_seed_server.py"
    let now = FDSeedClock.now
    let workDirectory: URL
    let sharedFolder: URL
    let seedSeeder: SQLiteTestSeeder
    let editorStorage: TemporaryStorage
    let recordings = FDSeedEnvironment.recordings()
    private(set) var models: Models!
    private(set) var registered: [CloudModel] = []
    private(set) var entries: [Entry] = []
    private(set) var timings: [(String, Double)] = []
    private var hintItems: [String: String] = [:]
    private var approvalSubscriptions: [Conversation.ID: AnyCancellable] = [:]
    private var approvalPolicy: (ModelToolApprovalRequest) -> Approval = { _ in .deny }
    private var createdByRun: Set<Conversation.ID> = []
    private var deletedRowsByConversation: [Conversation.ID: [Message]] = [:]
    private let originalDynamicInfo: Bool
    private let originalConfirmation: Bool

    init(endpoint: String) throws {
        self.endpoint = endpoint
        workDirectory = try FDSeedEnvironment.makeWorkDirectory("seed")
        sharedFolder = workDirectory.appendingPathComponent("SharedFolder", isDirectory: true)
        let seedDBDir = workDirectory.appendingPathComponent("SeedDB", isDirectory: true)
        try FileManager.default.createDirectory(at: sharedFolder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: seedDBDir, withIntermediateDirectories: true)
        seedSeeder = try SQLiteTestSeeder(databaseDir: seedDBDir)
        try FDSeedMedia.photoJPEG(seed: 11, width: 640, height: 480, label: "photo.jpg").write(to: sharedFolder.appendingPathComponent("photo.jpg"))
        try FDSeedMedia.alphaPNG(seed: 12, side: 256, label: "alpha.png").write(to: sharedFolder.appendingPathComponent("alpha.png"))
        editorStorage = TemporaryStorage(id: "fdseed-\(UUID().uuidString)")
        originalDynamicInfo = ModelManager.shared.includeDynamicSystemInfo
        originalConfirmation = ModelToolAuthorization.requiresConfirmation
    }

    func setUp() {
        let manager = ModelManager.shared
        func register(_ identifier: String, _ name: String, _ context: ModelContextLength, _ capabilities: Set<ModelCapabilities>) -> ModelManager.ModelIdentifier {
            let model = CloudModel(
                deviceId: Storage.deviceId, model_identifier: identifier, endpoint: endpoint, token: Self.token, headers: [:],
                context: context, capabilities: capabilities, comment: "fd6-seed scripted DeepSeek-compatible server", name: name, response_format: .chatCompletions,
            )
            manager.insertCloudModel(model)
            registered.append(model)
            return model.id
        }
        models = Models(
            chat: register("deepseek-chat", "Seed DeepSeek Chat", .long_100k, [.tool, .visual, .auditory]),
            textOnly: register("deepseek-chat", "Seed Text Only", .long_100k, [.tool]),
            small: register("deepseek-chat", "Seed Small Context", .short_4k, [.tool]),
            reasoner: register("deepseek-reasoner", "Seed DeepSeek Reasoner", .long_100k, [.tool, .preservedThinking]),
            chatAlt: register("deepseek-chat", "Seed DeepSeek Chat (second entry)", .long_100k, [.tool, .visual]),
        )
        manager.includeDynamicSystemInfo = true
        ModelToolAuthorization.requiresConfirmation = true
        let folder = sharedFolder
        let tools: [any ModelTool] = [MTFlowDownScriptTool(sharedFolder: { folder }), MTWebScraperTool(), MTQueryCalendarTool()]
        ModelToolsManager.shared.toolSetProvider = { ModelToolSet(tools: tools) }

        hintItems[String(localized: "User cancelled the operation.")] = "hint:cancelled"
        hintItems[ConversationSession.visualInputUnsupportedHintText] = "hint:visual-unsupported"
        hintItems[String(localized: "Some messages have been removed to fit the model context length.")] = "hint:context-trimmed"
        for reason in [PromptCacheResetReason.modelChanged, .toolsChanged, .contextTrimmed, .earlierMessagesChanged, .systemPromptChanged, .other] {
            hintItems[reason.hintText] = "hint:cache-reset"
        }
    }

    /// Leaves the simulator as it was: the run's conversations are deleted from the live database, the models removed.
    func tearDown() {
        approvalSubscriptions.removeAll()
        ModelToolsManager.shared.toolSetProvider = nil
        ModelToolAuthorization.requiresConfirmation = originalConfirmation
        ModelManager.shared.includeDynamicSystemInfo = originalDynamicInfo
        for id in createdByRun { ConversationManager.shared.deleteConversation(identifier: id) }
        for model in registered { ModelManager.shared.removeCloudModel(identifier: model.id) }
        editorStorage.removeAll()
        seedSeeder.close()
    }

    // MARK: Order

    func run() async throws {
        let writer = FDSeedLegacyWriter(seeder: seedSeeder, modelID: models.chat)
        // Rows removed before the last launch go in first, then the launch clean-up empties them, as
        // 5.x clearDeletedRecords did. Everything the pipeline removes later keeps its content.
        try await timed("storage: removed before launch") {
            let removed = try writer.removedRowsBeforeLaunch(now: self.now)
            self.addStorage(removed.active)
            self.addStorage(removed.removed)
            let cutoff = self.now.addingTimeInterval(-Storage.DeleteAfterDuration)
            try self.seedSeeder.clearRemovedContent(modifiedAfter: cutoff)
        }

        let chatZH = try await timed("chat-zh") { try await self.chatZH() }
        let reasoning = try await timed("reasoning") { try await self.reasoning() }
        try await timed("edge-text") { try await self.edgeText() }
        try await timed("long-reply") { try await self.longReply() }
        try await timed("parallel-tools") { try await self.parallelTools() }
        try await timed("tool-failures") { try await self.toolFailures() }
        try await timed("tool-cancel") { try await self.toolCancel() }
        try await timed("tool-round-limit") { try await self.toolRoundLimit() }
        try await timed("generated-image") { try await self.generatedImage() }
        try await timed("errors") { try await self.errors() }
        try await timed("cancel-stream") { try await self.cancelStream() }
        try await timed("retry-restore") { try await self.retryRestore() }
        try await timed("edit-delete") { try await self.editDelete() }
        try await timed("attachments-vision") { try await self.attachmentsVision() }
        try await timed("attachments-text") { try await self.attachmentsText() }
        try await timed("prompt-cache-trim") { try await self.promptCacheTrim() }
        try await timed("prompt-cache-reset") { try await self.promptCacheReset() }
        try await timed("auto-rename") { try await self.autoRename() }
        try await timed("template") { try await self.template() }
        try await timed("compressed") { try await self.compressed(source: chatZH) }
        try await timed("duplicated") { try await self.duplicated(source: reasoning) }
        try await timed("shortcut") { try await self.shortcut() }
        try await timed("welcome-guide") { try await self.welcomeGuide() }

        try await timed("storage: legacy rows") {
            try self.addStorage(writer.webSearchPreAction())
            try self.addStorage(writer.webSearchToolPath())
            let scraper = MTWebScraperTool().interfaceName
            let script = MTFlowDownScriptTool(sharedFolder: { nil }).interfaceName
            try self.addStorage(writer.toolRowsBefore497(scraperName: scraper, scriptName: script))
            try self.addStorage(writer.attachmentHintAndLegacyErrors())
            try self.addStorage(writer.fractionalThinking(now: self.now))
        }
        try await timed("storage: removed after launch") {
            let active = try #require(self.entries.first { $0.scenario == "removed-rows" })
            try self.addStorage(writer.removedRowsAfterLaunch(now: self.now, activeConversation: active.id))
        }
    }

    // MARK: Helpers

    private func timed<T>(_ name: String, _ body: () async throws -> T) async throws -> T {
        let start = Date()
        defer { timings.append((name, Date().timeIntervalSince(start))) }
        return try await body()
    }

    private func addStorage(_ conversation: FDSeedStorageConversation) {
        createdByRun.insert(conversation.id)
        entries.append(.init(scenario: conversation.scenario, id: conversation.id, writer: "storage", sourceCommits: conversation.sourceCommits, notes: conversation.notes))
    }

    private func note(_ id: Conversation.ID, _ text: String) {
        guard let index = entries.lastIndex(where: { $0.id == id }) else { return }
        entries[index].notes.append(text)
    }

    private func text(_ fixture: String) -> FDSeedEnvironment.Recording {
        recordings[fixture] ?? .init(prompt: fixture, content: fixture, reasoning: "", recordedAt: "")
    }

    @discardableResult
    private func makeConversation(_ scenario: String, model: ModelManager.ModelIdentifier, title: String? = nil, autoRename: Bool = false, icon: String? = nil) async -> ConversationSession {
        let conversation = ConversationManager.shared.createNewConversation {
            if let title { $0.update(\.title, to: title) } else if !autoRename { $0.update(\.title, to: "Seed \(scenario)") }
            $0.update(\.modelId, to: model)
            $0.update(\.shouldAutoRename, to: autoRename)
            if let icon { $0.update(\.icon, to: FDSeedRowFactory.icon(icon)) }
        }
        createdByRun.insert(conversation.id)
        entries.append(.init(scenario: scenario, id: conversation.id, writer: "pipeline", modelId: model))
        return await attach(conversation.id, model: model)
    }

    private func attach(_ id: Conversation.ID, model: ModelManager.ModelIdentifier) async -> ConversationSession {
        let session = ConversationSessionManager.shared.session(for: id)
        await session.waitUntilOpen()
        session.models.chat = model
        let gate = session.toolApprovalGate
        approvalSubscriptions[id] = gate.pendingRequest.compactMap { $0 }.sink { [weak self, weak session] request in
            MainActor.assumeIsolated {
                guard let self else { return }
                switch self.approvalPolicy(request) {
                case .approve: gate.resolve(request.id, with: .approve)
                case .deny: gate.resolve(request.id, with: .deny)
                case .cancel: session?.cancelCurrentTask {}
                }
            }
        }
        return session
    }

    /// The app quit and opened again: a fresh session read from storage.
    private func relaunch(_ session: ConversationSession, model: ModelManager.ModelIdentifier) async -> ConversationSession {
        let id = session.id
        ConversationSessionManager.shared.invalidateSession(for: id)
        return await attach(id, model: model)
    }

    /// One turn as the composer sends it, waiting for the pipeline to finish.
    @discardableResult
    private func send(
        _ session: ConversationSession, _ text: String, model: ModelManager.ModelIdentifier, tools: Bool = false,
        attachments: [RichEditorView.Object.Attachment] = [], timeout: Duration = .seconds(180),
    ) async throws -> Message? {
        session.models.chat = model
        let finished = ConvTest.Flag()
        session.doInfere(modelID: model, inputObject: .init(text: text, attachments: attachments, options: [.tools: .bool(tools)])) { finished.value = true }
        try await ConvTest.waitUntil(timeout: timeout, pollInterval: .milliseconds(50)) { finished.value }
        // The file work the main thread handed to the conversation's queue (step 3, commit 3.5).
        try await DataAreaQueue.conversation(session.id).perform {}
        return session.messages.last { $0.role == .assistant }
    }

    private func settle(_ session: ConversationSession) async throws {
        try await ConvTest.waitUntil(timeout: .seconds(30), pollInterval: .milliseconds(50)) { session.currentTask == nil }
        try await Task.sleep(for: .milliseconds(300))
        try await DataAreaQueue.conversation(session.id).perform {}
    }

    private func hints(_ session: ConversationSession) -> [String] { session.messages.filter { $0.role == .hint }.map(\.document) }

    // MARK: Scenarios through the pipeline

    private func chatZH() async throws -> Conversation.ID {
        let session = await makeConversation("chat-zh", model: models.chat, icon: "\u{1F4DA}")
        try await send(session, "[seed:chat-zh] " + text("chat_zh_markdown").prompt, model: models.chat)
        try await send(session, "[seed:chat-zh] Now in English: " + text("chat_en").prompt, model: models.chat)
        try await send(session, "[seed:chat-zh] \u{8C22}\u{8C22}\u{FF0C}\u{5C31}\u{5230}\u{8FD9}\u{91CC}\u{5427}\u{3002}", model: models.chat)
        ConversationManager.shared.editConversation(identifier: session.id) { $0.update(\.isFavorite, to: true) }
        note(session.id, "Favorited with ConversationManager.editConversation, as the sidebar menu does.")
        return session.id
    }

    private func reasoning() async throws -> Conversation.ID {
        let session = await makeConversation("reasoning", model: models.reasoner, icon: "\u{1F9E0}")
        try await send(session, "[seed:reasoning] " + text("reasoner_zh").prompt, model: models.reasoner)
        try await send(session, "[seed:reasoning] " + text("reasoner_en").prompt, model: models.reasoner)
        return session.id
    }

    private func edgeText() async throws {
        let session = await makeConversation("edge-text", model: models.chat)
        let turns = [
            "[seed:edge-text] Say hello in Arabic and Hebrew \u{0645}\u{0631}\u{062D}\u{0628}\u{0627} \u{05E9}\u{05DC}\u{05D5}\u{05DD} with emoji \u{1F30D}\u{2728}",
            "[seed:edge-text] Just a thumbs up please.",
            "[seed:edge-text] Start a Swift snippet but don't finish it.",
            "[seed:edge-text] Reply with nothing at all.",
            "[seed:edge-text] A small table with odd cells, please.",
            "[seed:edge-text] Think about it, but don't answer.",
        ]
        for turn in turns { try await send(session, turn, model: models.chat) }
    }

    private func longReply() async throws {
        let session = await makeConversation("long-reply", model: models.chat)
        try await send(session, "[seed:long-reply] Write the longest answer you can about storage engines.", model: models.chat, timeout: .seconds(300))
    }

    private func parallelTools() async throws {
        let session = await makeConversation("parallel-tools", model: models.chat, icon: "\u{1F6E0}\u{FE0F}")
        approvalPolicy = { _ in .approve }
        defer { approvalPolicy = { _ in .deny } }
        try await send(session, "[seed:parallel-tools] Check my other chats, open photo.jpg and alpha.png from my shared folder, and read notaurl.", model: models.chat, tools: true)
    }

    private func toolFailures() async throws {
        let session = await makeConversation("tool-failures", model: models.reasoner)
        // The script tool shows its code on the approval card; the calendar tool does not.
        approvalPolicy = { $0.code != nil ? .approve : .deny }
        defer { approvalPolicy = { _ in .deny } }
        try await send(session, "[seed:tool-failures] Check my calendar for next week, the weather in Tokyo, and run the cleanup script.", model: models.reasoner, tools: true)
        note(session.id, "Tool calls carry Gemini extra_content.google.thought_signature, stored as tool_extra_fields. The calendar call is denied, get_weather does not exist, the script throws.")
    }

    private func toolCancel() async throws {
        let session = await makeConversation("tool-cancel", model: models.chat)
        approvalPolicy = { _ in .cancel }
        defer { approvalPolicy = { _ in .deny } }
        try await send(session, "[seed:tool-cancel] Run the long job in a script.", model: models.chat, tools: true)
        note(session.id, "Stopped while the script call waited for approval.")
    }

    private func toolRoundLimit() async throws {
        let session = await makeConversation("tool-round-limit", model: models.chat)
        try await send(session, "[seed:tool-round-limit] Keep reading the bad-url pages until one works.", model: models.chat, tools: true, timeout: .seconds(600))
    }

    private func generatedImage() async throws {
        let session = await makeConversation("generated-image", model: models.chat, icon: "\u{1F3A8}")
        try await send(session, "[seed:generated-image] Draw a soft gradient.", model: models.chat)
        try await send(session, "[seed:generated-image] Another one, no caption this time.", model: models.chat)
    }

    private func errors() async throws {
        let session = await makeConversation("errors", model: models.chat)
        try await send(session, "[seed:errors] First try (the server answers HTTP 500).", model: models.chat)
        try await send(session, "[seed:errors] Second try (the stream breaks after some thinking).", model: models.chat)
        try await send(session, "[seed:errors] Third try.", model: models.chat)
    }

    private func cancelStream() async throws {
        let session = await makeConversation("cancel-stream", model: models.chat)
        session.models.chat = models.chat
        let finished = ConvTest.Flag()
        session.doInfere(modelID: models.chat, inputObject: .init(text: "[seed:cancel-stream] Tell me a very long story.", options: [.tools: .bool(false)])) { finished.value = true }
        try await ConvTest.waitUntil(timeout: .seconds(60), pollInterval: .milliseconds(50)) {
            (session.messages.last { $0.role == .assistant }?.document.count ?? 0) >= 20
        }
        session.cancelCurrentTask {}
        try await ConvTest.waitUntil(timeout: .seconds(60), pollInterval: .milliseconds(50)) { finished.value }
        try await DataAreaQueue.conversation(session.id).perform {}
        note(session.id, "Cancelled mid-stream; the server kept the connection open with keep-alive comments.")
    }

    private func retryRestore() async throws {
        let session = await makeConversation("retry-restore", model: models.chat)
        let first = try await send(session, "[seed:retry-restore] Explain why databases use a journal.", model: models.chat)
        var reply = try #require(first)
        for _ in 0 ..< 3 {
            let previous = reply.objectId
            session.retry(byClearAfter: previous)
            try await ConvTest.waitUntil(timeout: .seconds(120), pollInterval: .milliseconds(50)) {
                guard let last = session.messages.last(where: { $0.role == .assistant }) else { return false }
                return last.objectId != previous && session.currentTask == nil && !last.document.isEmpty
            }
            reply = try #require(session.messages.last { $0.role == .assistant })
        }
        try await settle(session)
        let versions = session.previousVersions(of: reply)
        #expect(versions.count >= 3)
        let target = try #require(versions.dropFirst().first)
        session.restorePreviousVersion(id: target.id, for: reply.objectId)
        try await ConvTest.waitUntil(timeout: .seconds(30), pollInterval: .milliseconds(50)) {
            session.messages.last { $0.role == .assistant }?.document == target.document
        }
        try await send(session, "[seed:retry-restore] Thanks, that version is the one.", model: models.chat)
        note(session.id, "Retried three times, then restored the second-newest earlier version.")
    }

    private func editDelete() async throws {
        let session = await makeConversation("edit-delete", model: models.chat)
        for index in 1 ... 4 { try await send(session, "[seed:edit-delete] Message \(index).", model: models.chat) }
        let replies = session.messages.filter { $0.role == .assistant }
        let users = session.messages.filter { $0.role == .user && !session.isAttachmentHolder($0) }
        #expect(replies.count == 4 && users.count == 4)
        guard replies.count == 4, users.count == 4 else { return }

        let edited = replies[0]
        let editedText = edited.document + "\n\n(edited in place)"
        session.update(messageIdentifier: edited.objectId, content: editedText)
        try await ConvTest.waitUntil(timeout: .seconds(30), pollInterval: .milliseconds(50)) {
            session.messages.first { $0.objectId == edited.objectId }?.document == editedText
        }

        let removedRow = replies[1]
        let removed = removedRow.objectId
        deletedRowsByConversation[session.id, default: []].append(removedRow)
        session.delete(messageIdentifier: removed)
        try await ConvTest.waitUntil(timeout: .seconds(30), pollInterval: .milliseconds(50)) { !session.messages.contains { $0.objectId == removed } }

        let redoRow = users[3]
        let redoReplyRow = replies[3]
        let redo = redoRow.objectId
        deletedRowsByConversation[session.id, default: []].append(contentsOf: [redoRow, redoReplyRow])
        session.noteResending(redo)
        let deleted = ConvTest.Flag()
        session.deleteCurrentAndAfter(messageIdentifier: redo) { deleted.value = true }
        try await ConvTest.waitUntil(timeout: .seconds(30), pollInterval: .milliseconds(50)) { deleted.value }
        try await send(session, "[seed:edit-delete] Message 4 (redo), with more detail.", model: models.chat)
        note(session.id, "Reply 1 edited in place, reply 2 deleted on its own, message 4 redone (deleted with its reply, then sent again).")
    }

    private func imageAttachment(_ data: Data) async throws -> RichEditorView.Object.Attachment {
        let attachment = await RichEditorView.Object.Attachment.makeImageAttachment(data: data, storage: editorStorage)
        return try #require(attachment)
    }

    private func audioAttachment() async throws -> RichEditorView.Object.Attachment {
        let transcoded = try await AudioTranscoder.transcode(url: FDSeedEnvironment.sampleAudioURL)
        return try await RichEditorView.Object.Attachment.makeAudioAttachment(transcoded: transcoded, storage: editorStorage, suggestedName: "sample.m4a")
    }

    private func attachmentsVision() async throws {
        let session = await makeConversation("attachments-vision", model: models.chat, icon: "\u{1F5BC}\u{FE0F}")
        let attachments = try await [
            imageAttachment(FDSeedMedia.photoJPEG(seed: 21, width: 1024, height: 768, label: "photo")),
            imageAttachment(FDSeedMedia.alphaPNG(seed: 22, side: 384, label: "alpha")),
            imageAttachment(FDSeedMedia.largePNG(width: 3000, height: 2000, seed: 23)),
            audioAttachment(),
        ]
        try await send(session, "[seed:attachments-vision] What is in these pictures and the recording?", model: models.chat, attachments: attachments)
        try await send(session, "[seed:attachments-vision] Thanks! Which one is the widest?", model: models.chat)
        note(session.id, "JPEG 1024x768, PNG with alpha 384x384, PNG 3000x2000 stored scaled to 2048 as JPEG, m4a transcoded; the model has visual and auditory capabilities.")
    }

    private func attachmentsText() async throws {
        let session = await makeConversation("attachments-text", model: models.textOnly)
        let notesURL = workDirectory.appendingPathComponent("meeting-notes.txt")
        try "Meeting notes\n\n- Ship the converter preview\n- Collect legacy databases from testers\n- \u{786E}\u{8BA4}\u{8FC1}\u{79FB}\u{987A}\u{5E8F}\n".write(to: notesURL, atomically: true, encoding: .utf8)
        let notes = try #require(RichEditorView.Object.Attachment(file: notesURL, storage: editorStorage))
        let pdf = FDSeedMedia.reportPDF()
        let report = RichEditorView.Object.Attachment(type: .text, name: "quarterly-report.pdf", textRepresentation: FDSeedMedia.pdfText(pdf), storageSuffix: "quarterly-report.pdf")
        let page = String(repeating: "Example Domain. This domain is for use in illustrative examples in documents. You may use this domain in literature without prior coordination or asking for permission. ", count: 40)
        let web = RichEditorView.Object.Attachment(type: .text, name: "Example Domain", textRepresentation: page)
        let pastedURL = editorStorage.storageDir.appendingPathComponent(NSLocalizedString("Pasteboard", comment: "") + "-\(UUID().uuidString)").appendingPathExtension("txt")
        try String(repeating: "Pasted log line: request finished in 42 ms with status 200.\n", count: 120).write(to: pastedURL, atomically: true, encoding: .utf8)
        let pasted = try #require(RichEditorView.Object.Attachment(file: pastedURL, storage: editorStorage))
        let attachments = try await [notes, report, web, pasted, imageAttachment(FDSeedMedia.photoJPEG(seed: 24, width: 800, height: 600, label: "no vision")), audioAttachment()]
        try await send(session, "[seed:attachments-text] Summarise the notes, the report, the page and what I pasted.", model: models.textOnly, attachments: attachments)
        note(session.id, "Text file, PDF imported as text, a web page, pasted text, plus a picture and a recording sent to a model without visual or auditory capability.")
    }

    private func promptCacheTrim() async throws {
        var session = await makeConversation("prompt-cache-trim", model: models.small)
        let trimmed = String(localized: "Some messages have been removed to fit the model context length.")
        let reset = PromptCacheResetReason.contextTrimmed.hintText
        var turn = 0
        func next() async throws {
            turn += 1
            try await send(session, "[seed:prompt-cache-trim] Turn \(turn): keep going.", model: models.small)
        }
        try await next()
        try await next()
        // With no request sent in this session yet, a new cut shows the trim hint; in the same session it is a cache reset.
        for _ in 0 ..< 4 where !hints(session).contains(trimmed) {
            session = await relaunch(session, model: models.small)
            try await next()
        }
        for _ in 0 ..< 3 where !hints(session).contains(reset) { try await next() }
        note(session.id, "4k context model; the session was reopened before the turn that first overflowed, as after a relaunch.")
    }

    private func promptCacheReset() async throws {
        let session = await makeConversation("prompt-cache-reset", model: models.chat)
        try await send(session, "[seed:prompt-cache-reset] First turn.", model: models.chat, tools: true)
        try await send(session, "[seed:prompt-cache-reset] Second turn on another model.", model: models.chatAlt, tools: true)
        try await send(session, "[seed:prompt-cache-reset] Third turn without tools.", model: models.chatAlt, tools: false)
        note(session.id, "Model changed on turn 2, tools turned off on turn 3.")
    }

    private func autoRename() async throws {
        let session = await makeConversation("auto-rename", model: models.chat, autoRename: true)
        try await send(session, "[seed:auto-rename] " + text("chat_en").prompt, model: models.chat)
        note(session.id, "Created with the default title; renamed by the metadata tool call (save_conversation_metadata) after the first reply.")
    }

    // MARK: App entry points

    private func template() async throws {
        let template = ChatTemplate(
            name: "Seed template", avatar: FDSeedRowFactory.icon("\u{1F1EB}\u{1F1F7}", size: 64),
            prompt: "You translate everything the user writes into English. Keep it short.", inheritApplicationPrompt: false,
        )
        let id = ChatTemplateManager.shared.createConversationFromTemplate(template)
        createdByRun.insert(id)
        entries.append(.init(scenario: "template", id: id, writer: "pipeline", modelId: models.chat, notes: ["Created by ChatTemplateManager.createConversationFromTemplate (not inheriting the app prompt, so the app's system row is deleted), then one turn; the conversation was renamed by the metadata call."]))
        hintItems[String(localized: "This conversation is based on the template: \(template.name).")] = "conv:template"
        ConversationManager.shared.editConversation(identifier: id) { $0.update(\.modelId, to: self.models.chat) }
        let session = await attach(id, model: models.chat)
        try await settle(session)
        try await send(session, "[seed:template] Bonjour ! Comment \u{00E7}a va ?", model: models.chat)
    }

    private func compressed(source: Conversation.ID) async throws {
        let title = try #require(ConversationManager.shared.conversation(identifier: source)?.title)
        var created: Conversation.ID?
        var outcome: Result<Conversation.ID, Error>?
        ConversationManager.shared.compressConversation(identifier: source, model: models.chat, onConversationCreated: { created = $0 }, completion: { outcome = $0 })
        try await ConvTest.waitUntil(timeout: .seconds(120), pollInterval: .milliseconds(50)) { outcome != nil }
        let id = try #require(created)
        createdByRun.insert(id)
        if case let .failure(error) = outcome { Issue.record(error) }
        hintItems[String(localized: "This conversation is created by compressing \"\(title)\".")] = "conv:compressed"
        entries.append(.init(scenario: "compressed", id: id, writer: "pipeline", modelId: models.chat, notes: ["ConversationManager.compressConversation of the chat-zh conversation; the summary is streamed from the scripted server."]))
    }

    private func duplicated(source: Conversation.ID) async throws {
        let id = try #require(ConversationManager.shared.duplicateConversation(identifier: source))
        try await DataAreaQueue.conversation(id).perform {}
        createdByRun.insert(id)
        entries.append(.init(scenario: "duplicated", id: id, writer: "app-api", modelId: models.reasoner, notes: ["ConversationManager.duplicateConversation of the reasoning conversation."]))
    }

    private func shortcut() async throws {
        let answer = text("chat_en")
        let conversation = await InferenceIntentHandler.persistQuickReplyConversation(
            modelIdentifier: models.chat, userMessage: "[seed:shortcut] " + answer.prompt, attachments: [],
            response: answer.content, reasoning: "", date: now, titleSource: answer.prompt,
        )
        try await DataAreaQueue.conversation(conversation.id).perform {}
        createdByRun.insert(conversation.id)
        entries.append(.init(scenario: "shortcut", id: conversation.id, writer: "app-api", modelId: models.chat, notes: ["InferenceIntentHandler.persistQuickReplyConversation, as a Shortcuts quick reply saves it; the reply text is the recorded DeepSeek answer."]))
    }

    /// The guide ConversationManager.createNewConversation writes into the first conversation of a fresh install.
    static let guideText = String(localized:
        """
        **Welcome to FlowDown🐦**, a blazing fast and smooth client app for LLMs with respect of your privacy.

        Use Apple Intelligence or _run local models_ on supported devices. You can also _configure cloud models_ with your own provider.

        💡 For more information, check out [our wiki](https://flowdown.ai/docs/).

        ---
        **What to do next?**

        1. Select or _add a new model_, and **create a new conversation**.
        2. Later, you can go to **Settings** to customize your experience.
        3. For any issues, feel free to [contact us](https://discord.gg/UHKMRyJcgc).

        ✨ **Enjoy your FlowDown experience!**
        """)

    /// The guide only appears when the app has at most one conversation, so a guide the host app wrote at launch is taken
    /// when it is still as written; otherwise the same steps run here in the same order.
    private func welcomeGuide() async throws {
        let manager = ConversationManager.shared
        manager.scanAll()
        let pristine = manager.conversations.value.lazy.map(\.value).first { conversation in
            let rows = manager.message(within: conversation.id)
            return rows.count == 2 && rows[0].role == .assistant && rows[0].document == Self.guideText && rows[1].role == .system
        }
        if let pristine {
            entries.append(.init(scenario: "welcome-guide", id: pristine.id, writer: "app-launch", modelId: models.chat, notes: ["Written by ConversationManager.createNewConversation when the test host launched with no conversations."]))
            return
        }
        let conversation = FlowDownTestContext.makeConversation(title: String(localized: "Conversation")) {
            $0.update(\.modelId, to: self.models.chat)
        }
        createdByRun.insert(conversation.id)
        manager.scanAll()
        let session = ConversationSessionManager.shared.session(for: conversation.id)
        await session.waitUntilOpen()
        session.appendNewMessage(role: .assistant) { $0.update(\.document, to: Self.guideText) }
        session.save()
        session.notifyMessagesDidChange()
        manager.editConversation(identifier: conversation.id) {
            $0.update(\.title, to: String(localized: "Introduction to FlowDown"))
            $0.update(\.icon, to: "\u{1F973}".textToImage(size: 128)?.pngData() ?? .init())
            $0.update(\.shouldAutoRename, to: false)
        }
        session.prepareSystemPrompt()
        session.save()
        await FlowDownTestContext.flushConversation(conversation.id)
        entries.append(.init(scenario: "welcome-guide", id: conversation.id, writer: "app-api", modelId: models.chat, notes: ["The simulator already had conversations, so the steps of ConversationManager.createNewConversation's guide branch ran here: guide row, title, icon, then the system prompt."]))
    }

    // MARK: Export

    /// Materializes every 6.0 `.fdconv` conversation produced by the pipeline scenarios into `seedStorage` in exact
    /// legacy 5.x SQLite row format (including 5.x `attachment_holder` rows for generated and tool-provided images)
    /// so downstream migration/converter fixture tests exercise the full 31-conversation legacy seed database.
    private func materializePipelineConversations() async throws {
        let generatedImagePrefix = String(localized: "Generated Image")
        let toolImageName = String(localized: "Tool Provided Image")
        let receivedImageText = String(localized: "Received an image")
        let factory = FDSeedRowFactory()
        var usedMessageIds: Set<String> = []
        var usedAttachmentIds: Set<String> = []

        for entry in entries where entry.writer != "storage" {
            try await DataAreaQueue.conversation(entry.id).perform {}
            guard let liveConv = ConversationManager.shared.conversation(identifier: entry.id) else { continue }
            let session = ConversationSessionManager.shared.session(for: entry.id)
            await session.waitUntilOpen()

            let convCopy = Conversation(deviceId: Storage.deviceId)
            convCopy.objectId = liveConv.objectId
            convCopy.title = liveConv.title
            convCopy.icon = liveConv.icon
            convCopy.isFavorite = liveConv.isFavorite
            convCopy.shouldAutoRename = liveConv.shouldAutoRename
            convCopy.modelId = (liveConv.modelId?.isEmpty == false) ? liveConv.modelId : entry.modelId
            convCopy.creation = liveConv.creation
            convCopy.modified = liveConv.modified
            convCopy.removed = liveConv.removed

            var messagesToInsert: [Message] = []
            var attachmentsToInsert: [Attachment] = []

            func cloneMessage(_ row: Message) -> Message {
                let copy = Message(deviceId: Storage.deviceId)
                let messageId = usedMessageIds.insert(row.objectId).inserted ? row.objectId : UUID().uuidString
                copy.objectId = messageId
                copy.conversationId = entry.id
                copy.creation = row.creation
                copy.modified = row.modified
                copy.removed = row.removed
                copy.role = row.role
                copy.thinkingDuration = row.thinkingDuration
                copy.reasoningContent = row.reasoningContent
                copy.isThinkingFold = row.isThinkingFold
                copy.document = row.document
                copy.webSearchStatus = row.webSearchStatus
                copy.toolStatus = row.toolStatus
                copy.metadata = row.metadata
                return copy
            }

            func cloneAttachment(_ att: Attachment, messageId: String) -> Attachment {
                let copy = Attachment(deviceId: Storage.deviceId)
                let attachmentId = usedAttachmentIds.insert(att.objectId).inserted ? att.objectId : UUID().uuidString
                copy.objectId = attachmentId
                copy.messageId = messageId
                copy.type = att.type
                copy.name = att.name
                copy.storageSuffix = att.storageSuffix
                copy.data = att.data
                copy.previewImageData = att.previewImageData
                copy.imageRepresentation = att.imageRepresentation
                copy.representedDocument = att.representedDocument
                copy.creation = att.creation
                copy.modified = att.modified
                copy.removed = att.removed
                return copy
            }

            for row in session.messages {
                let msgCopy = cloneMessage(row)
                var meta = row.metadata.flatMap { try? JSONSerialization.jsonObject(with: $0, options: [.fragmentsAllowed]) as? [String: Any] } ?? [:]
                if meta["previous_versions"] != nil, meta["version_created_at"] == nil {
                    meta["version_created_at"] = Double(ConversationTimestamp.milliseconds(of: row.creation) + 1000)
                    msgCopy.metadata = FDSeedRowFactory.json(meta)
                }

                let rowAttachments = session.attachments(for: row.objectId)
                if row.role == .assistant {
                    let generatedImages = rowAttachments.filter { $0.name.hasPrefix(generatedImagePrefix) }
                    let otherAttachments = rowAttachments.filter { !$0.name.hasPrefix(generatedImagePrefix) }
                    if !generatedImages.isEmpty {
                        if msgCopy.document.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            msgCopy.document = receivedImageText
                        }
                        messagesToInsert.append(msgCopy)
                        for att in otherAttachments { attachmentsToInsert.append(cloneAttachment(att, messageId: msgCopy.objectId)) }
                        for (index, att) in generatedImages.enumerated() {
                            let holder = factory.message(
                                entry.id, .user,
                                at: row.creation.addingTimeInterval(0.001 * Double(index + 1)),
                                document: receivedImageText,
                                metadata: ["attachment_holder": true],
                            )
                            messagesToInsert.append(holder)
                            attachmentsToInsert.append(cloneAttachment(att, messageId: holder.objectId))
                        }
                        continue
                    }
                } else if row.role == .toolHint {
                    let toolImages = rowAttachments.filter { $0.name == toolImageName }
                    let otherAttachments = rowAttachments.filter { $0.name != toolImageName }
                    if !toolImages.isEmpty {
                        messagesToInsert.append(msgCopy)
                        for att in otherAttachments { attachmentsToInsert.append(cloneAttachment(att, messageId: msgCopy.objectId)) }
                        let group = (meta["tool_call_group"] as? String) ?? UUID().uuidString
                        let holder = factory.message(
                            entry.id, .user,
                            at: row.creation.addingTimeInterval(0.001),
                            document: "Collected \(toolImages.count) attachments from tool \(row.toolStatus.name).",
                            metadata: ["attachment_holder": true, "tool_call_group": group],
                        )
                        messagesToInsert.append(holder)
                        for att in toolImages { attachmentsToInsert.append(cloneAttachment(att, messageId: holder.objectId)) }
                        continue
                    }
                }

                messagesToInsert.append(msgCopy)
                for att in rowAttachments { attachmentsToInsert.append(cloneAttachment(att, messageId: msgCopy.objectId)) }
            }

            if let deletedRows = deletedRowsByConversation[entry.id] {
                for deleted in deletedRows {
                    let copy = cloneMessage(deleted)
                    copy.removed = true
                    messagesToInsert.append(copy)
                }
                messagesToInsert.sort { $0.creation < $1.creation }
            }

            try FDSeedRowFactory.insert(into: seedSeeder, conversations: [convCopy], messages: messagesToInsert, attachments: attachmentsToInsert)
        }
    }

    func export() async throws -> ExportResult {
        try await materializePipelineConversations()
        try seedSeeder.checkpointAndClose()
        let ids = entries.map(\.id)
        let staging = workDirectory.appendingPathComponent("export", isDirectory: true)
        var file = staging.appendingPathComponent("database.db")
        for attempt in 1 ... 3 {
            try await Task.sleep(for: .milliseconds(200))
            try? FileManager.default.removeItem(at: staging)
            file = try FDSeedDatabaseFiles.copySingleFile(from: seedSeeder.databaseDir, to: staging)
            let db = try FDSQLite(path: file.path)
            let marks = Array(repeating: "?", count: ids.count).joined(separator: ",")
            let present = try db.scalar("SELECT COUNT(*) FROM Conversation WHERE objectId IN (\(marks))", ids).int
            if try db.scalar("PRAGMA integrity_check").string == "ok", present == Set(ids).count { break }
            if attempt == 3 { throw FDSQLite.Failure(description: "the copy of the seed database is incomplete (\(present) of \(ids.count) conversations)") }
        }

        let db = try FDSQLite(path: file.path)
        var dropped: [String: Int] = [:]
        try db.exec("CREATE TEMP TABLE keep (id TEXT PRIMARY KEY)")
        for id in Set(ids) { _ = try db.query("INSERT INTO keep (id) VALUES (?)", [id]) }
        let tables = try db.tables()
        func drop(_ table: String, where condition: String? = nil) throws {
            guard tables.contains(table) else { return }
            let filter = condition.map { " WHERE \($0)" } ?? ""
            dropped[table] = try db.scalar("SELECT COUNT(*) FROM \(table)\(filter)").int
            try db.exec("DELETE FROM \(table)\(filter)")
        }
        try drop("Conversation", where: "objectId NOT IN (SELECT id FROM keep)")
        try drop("Message", where: "conversationId NOT IN (SELECT id FROM keep)")
        try drop("Attachment", where: "messageId NOT IN (SELECT objectId FROM Message)")
        try drop("ConversationSummary", where: "conversationId NOT IN (SELECT id FROM keep)")
        try drop("Memory", where: "conversationId NOT IN (SELECT id FROM keep)")
        for table in ["CloudModel", "ModelContextServer", "UploadQueue", "ChatTemplate", "SyncMetadata", "SyncDeferredDeletion"] { try drop(table) }
        try db.exec("DROP TABLE keep")
        try db.exec("VACUUM")

        let integrity = try db.scalar("PRAGMA integrity_check").string
        let userVersion = try db.scalar("PRAGMA user_version").int
        var tableCounts: [String: Int] = [:]
        for table in try db.tables() { tableCounts[table] = try db.scalar("SELECT COUNT(*) FROM \(table)").int }

        var capabilities: [String: Set<String>] = [:]
        for model in registered { capabilities[model.id] = Set(model.capabilities.map(\.rawValue)) }
        var localized: [String: String] = [:]
        for key in ["Received an image", "Tool call denied.", "Cancelled by user.", "Tool Provided Image", "Generated Image"] { localized[key] = String(localized: String.LocalizationValue(key)) }
        localized["Pasteboard"] = NSLocalizedString("Pasteboard", comment: "")
        var iconItems: [Data: String] = [:]
        if let icon = InferenceIntentHandler.quickReplyIconEmoji.textToImage(size: 128)?.pngData() { iconItems[icon] = "conv:shortcut" }
        let context = FDSeedCoverage.Context(hintItems: hintItems, localized: localized, capabilities: capabilities, iconItems: iconItems)
        let reports = try FDSeedCoverage.analyze(db, conversationIDs: ids, context: context)

        var coverage: [String: [String]] = [:]
        var conversations: [[String: Any]] = []
        for entry in entries {
            guard let report = reports.first(where: { $0.id == entry.id }) else { continue }
            for item in report.coverage { coverage[item, default: []].append(entry.scenario) }
            var json = report.json
            json["scenario"] = entry.scenario
            json["writer"] = entry.writer
            json["source_commits"] = entry.sourceCommits
            json["notes"] = entry.notes
            conversations.append(json)
        }
        let missing = FDSeedCoverage.required.filter { coverage[$0] == nil }

        let out = FDSeedEnvironment.outputDirectory.appendingPathComponent("seed", isDirectory: true)
        try FDSeedDatabaseFiles.replaceDirectory(out)
        let target = out.appendingPathComponent("database.db")
        try FileManager.default.copyItem(at: file, to: target)
        let manifest: [String: Any] = [
            "kind": "fd6-seed",
            "generated_at": ISO8601DateFormatter().string(from: Date()),
            "run_started_at": ISO8601DateFormatter().string(from: now),
            "generator": [
                "suite": "FlowDownUnitTests/FDConvSeed/FDConvSeedTests.swift",
                "server": server,
                "fixtures": "Resources/DevKit/fixtures/fdconv_seed",
            ],
            "database": [
                "file": "database.db", "bytes": FDSeedDatabaseFiles.size(of: target), "user_version": userVersion,
                "integrity": integrity, "tables": tableCounts, "dropped_rows": dropped,
            ],
            "fixtures_recorded_at": recordings.mapValues(\.recordedAt),
            "models": registered.map { model -> [String: Any] in
                ["id": model.id, "name": model.name, "model_identifier": model.model_identifier, "context": model.context.rawValue, "capabilities": model.capabilities.map(\.rawValue).sorted()]
            },
            "timings_seconds": Dictionary(timings.map { ($0.0, ($0.1 * 100).rounded() / 100) }, uniquingKeysWith: +),
            "conversations": conversations,
            "coverage": coverage.mapValues { Array(Set($0)).sorted() },
            "required_coverage": FDSeedCoverage.required,
            "missing_coverage": missing,
            "notes": [
                "Only rows created by this run are kept. CloudModel, ModelContextServer, UploadQueue, ChatTemplate, SyncMetadata and SyncDeferredDeletion rows are dropped; message model_id values name the models listed above.",
                "writer: pipeline rows came from ConversationSession and the scripted server; app-api rows from an app entry point without a model call; storage rows were written with SQLiteTestSeeder, each citing the commit whose code wrote that shape.",
            ],
        ]
        try FDSeedDatabaseFiles.writeJSON(manifest, to: out.appendingPathComponent("manifest.json"))
        return ExportResult(file: target, integrity: integrity, missing: missing, exportedIDs: Set(reports.map(\.id)))
    }
}

// MARK: - Generated in the test process

/// The seed database of the fixture tests when no copy is on disk (CI, a plain test run): generated once per test
/// process by the pipeline above, with `FDSeedScriptedServer` answering from the committed recordings. A generation that
/// throws or leaves a coverage item out fails the tests that need the seed; nothing is skipped.
@MainActor
enum FDSeedGenerated {
    private static var generation: Task<URL, any Error>?

    /// The folder holding the generated database.db and manifest.json: always /tmp/fdseed-out/seed, which the Test
    /// workflow uploads when the job fails.
    static func directory() async throws -> URL {
        if let generation { return try await generation.value }
        let task = Task { try await generate() }
        generation = task
        return try await task.value
    }

    private static func generate() async throws -> URL {
        let start = ContinuousClock.now
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        let server = try FDSeedScriptedServer()
        try server.start()
        defer { server.stop() }
        let pipeline = try FDSeedPipeline(endpoint: server.endpoint)
        pipeline.server = "FlowDownUnitTests/FDConvSeed/FDSeedScriptedServer.swift (in the test process)"
        pipeline.setUp()
        defer { pipeline.tearDown() }
        let result: FDSeedPipeline.ExportResult
        do {
            // Debug builds of Storage print every statement: the generation runs with standard output silenced.
            result = try await FDSeedStandardOutput.silencedAsync {
                try await pipeline.run()
                return try await pipeline.export()
            }
        } catch {
            FDConv.report("fdconv seed: generation failed after \(server.requests.count) requests: \(error); last requests: \(server.requests.suffix(8))")
            throw error
        }
        guard result.integrity == "ok", result.missing.isEmpty else {
            throw FDSeedScriptedServer.Failure(description: "generated seed database: integrity \(result.integrity), coverage items missing \(result.missing)")
        }
        let seconds = ConversationFixtureTests.seconds(start)
        let directory = result.file.deletingLastPathComponent()
        FDConv.report("fdconv seed: generated in the test process in \(ConversationFixtureTests.format(seconds)) s, \(pipeline.entries.count) conversations, \(server.requests.count) requests to the scripted server, written to \(directory.path)")
        return directory
    }
}
