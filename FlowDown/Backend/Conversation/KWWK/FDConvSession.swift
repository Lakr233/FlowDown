import ChatClientKit
import Foundation
import KWWKAgent
import KWWKAI
import Storage
import UIKit

/// The 6.0 path of one conversation (component C5 of the step 2 design): its conversation file (`FDConvStore`) and a
/// kwwk agent, behind the `ConversationSession` the app already holds. `ConversationSessionManager` gives a session one
/// when the development switch (`KWWKPathSwitch`) is on as the session is made; the session's methods that would read
/// or write message rows hand over to it, and with the switch off nothing here runs.
///
/// - Rows: the view keeps reading `Storage.Message` rows. They are built in memory from the file
///   (`FDConvDisplayRows`), and the rows of a send are kept in memory while it runs. Nothing is written to the database
///   (decision 4); the conversation row alone still is (title, icon, favourite, auto-rename).
/// - Send: the user record (its files into the package, the context block with the timestamp sent), one system record
///   when the system sections or the tools differ from what the file holds, then an agent built from the file's
///   projection (`KWWKProjectionBridge`) runs `continue()`.
/// - Events: a reply is shown as it streams and written when it ends; tool results and the files tools return are
///   written as each call ends, every record under the last one of the send (the turn parent), the select rule applied
///   when the run ends (`keepLastLineOnActiveBranch`).
/// - Interrupted replies (decision 5 of Ato 5291): a stop, the app going to the background mid-reply, and an error each
///   write what was received as one record with stop reason "aborted"; a reply that completes after the app went to
///   the background replaces its record (`replaceInterruptedReply`).
/// - Hints, the system prompt and the rows other features add (`appendNewMessage`) go to the file too: a hint or
///   system row at once, others at `save()`.
final class FDConvSession: @unchecked Sendable {
    /// Where conversation packages are kept: `FDConvStore.defaultRoot()`. Tests use a folder of their own.
    static var packageRoot: () throws -> URL = { try FDConvStore.defaultRoot() }

    /// Shown instead of sending to a model the 6.0 path cannot run yet: one that makes images (PM decision 3).
    static var unsupportedModelNotice: String { String(localized: "This model isn't supported yet in the new conversation engine.") }

    /// Tells the user a send to such a model was refused. The composer asks before it sends (`ChatView`); a send that
    /// reaches the engine another way (a link, a shortcut) gets this notice, and nothing is written. Tests count it.
    static var presentUnsupportedModelNotice: () -> Void = {
        Indicator.present(title: "Not Supported", message: "This model isn't supported yet in the new conversation engine.", preset: .error)
    }

    /// Starts the agent's run (`continue()`). Tests stand in for it to make a run fail after part of a reply arrived.
    static var runAgent: @MainActor (Agent) async throws -> Void = { try await $0.continue() }

    let store: FDConvStore
    let conversationId: Conversation.ID
    /// Where kwwk sends a cloud model's requests; tests script it.
    var httpClient: any HTTPClient = URLSessionHTTPClient.shared

    private weak var session: ConversationSession?
    private var baseRows: [Row] = []
    private var baseAttachments: [Row.ID: [Attachment]] = [:]
    /// Rows added since the rows were last built from the file, in order: a send's rows, and the rows other features add.
    private var tail: [Row] = []
    private var tailAttachments: [Row.ID: [Attachment]] = [:]
    /// Rows other features added that are not in the file yet (see `save()`).
    private var pending: [Row.ID: Pending] = [:]
    /// Rows other features made empty to fill in later, with what `save()` last found in them. Any thread: the rows are
    /// filled in and saved off the main thread (compressing a conversation streams its summary into one).
    private let fillingLock = NSLock()
    private var filling: [Row.ID: (row: Row, signature: String?)] = [:]
    /// The send in progress: set while `perform` runs. Sends never overlap (`send`); the agent's events go to the turn
    /// they were sent for, never to this.
    private var turn: Turn?
    /// The latest send (`send`): only it clears the session's `currentTask` when it ends.
    private var latestSendId: UUID?
    /// Attachment bytes by file name: names are content hashes, so a name always holds the same bytes.
    private var attachmentCache: [String: Data] = [:]
    private var backgroundObserver: NSObjectProtocol?

    private struct Pending {
        var files: [RichEditorView.Object.Attachment] = []
        /// Made empty to be filled in later: written by the `save()` that finds it as the one before left it, so it goes
        /// in whole (see `filling`).
        let fillsLater: Bool
    }

    /// One send, from the user's message to the end of the run. Main thread only (it is handed to kwwk's callbacks, which
    /// hop to the main thread before they touch it).
    private final class Turn: @unchecked Sendable {
        let modelID: ModelManager.ModelIdentifier
        /// The record the next one goes under: the send's last record, never the active leaf read again mid-run.
        var parentId: String?
        var bridge: KWWKToolBridge?
        var live: Live?
        /// The tool rows of the run, by call id.
        var toolRows: [String: Row] = [:]
        /// The calls of the run's replies, by id: their group, their place among the reply's calls, their arguments.
        var calls: [String: (group: String?, index: Int, arguments: String)] = [:]
        var summary: AgentRunSummary?
        var cancelled = false
        var failed = false
        var followsToolResults = false
        var generatedImage = false
        /// The send has ended: events still on their way from its agent change nothing.
        var ended = false

        init(modelID: ModelManager.ModelIdentifier) { self.modelID = modelID }
    }

    /// The reply being received: its row (whose id its record gets), what kwwk sent so far, and the record written for it
    /// when the app went to the background.
    private final class Live {
        let row: Row
        var partial: KWWKAI.AssistantMessage?
        var interruptedId: String?
        var shownCount = 0

        init(row: Row) { self.row = row }
    }

    // MARK: Opening

    /// The engine of a session made while the switch is on: its package under `packageRoot`, converted from the database
    /// rows on the conversation's first open (they are only read). Nil when the file cannot be opened; the session then
    /// stays on today's path.
    static func open(for session: ConversationSession) -> FDConvSession? {
        let creation = ConversationManager.shared.conversation(identifier: session.id)?.creation ?? Date()
        do {
            let store = try FDConvStore.open(conversationId: session.id, creation: creation, root: packageRoot(), storage: sdb, localModels: localModelNames())
            Logger.app.infoFile("[KWWK] conversation \(session.id) opened from \(store.packageURL.lastPathComponent)")
            return FDConvSession(session: session, store: store)
        } catch {
            Logger.app.errorFile("[KWWK] cannot open the conversation file of \(session.id), it stays on today's path: \(error)")
            return nil
        }
    }

    /// On-device model ids and their names, which the conversion stores with a reply.
    static func localModelNames(_ manager: ModelManager = .shared) -> [String: String] {
        var names: [String: String] = [:]
        for model in manager.localModels.value {
            names[model.id] = model.model_identifier
        }
        if #available(iOS 26.0, macCatalyst 26.0, *) {
            let identifier = AppleIntelligenceModel.shared.modelIdentifier
            names[identifier] = manager.modelName(identifier: identifier)
        }
        names[PrivateCloudComputeCenter.modelIdentifier] = manager.modelName(identifier: PrivateCloudComputeCenter.modelIdentifier)
        return names
    }

    private init(session: ConversationSession, store: FDConvStore) {
        self.session = session
        self.store = store
        conversationId = session.id
        backgroundObserver = NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            self?.writeReplyReceivedSoFar()
        }
    }

    deinit {
        if let backgroundObserver { NotificationCenter.default.removeObserver(backgroundObserver) }
    }

    // MARK: Rows

    /// Builds the rows from the file again (opening, `refreshContentsFromDatabase`); rows not in the file yet stay after them.
    func reload() {
        session?.linkedContents.removeAll()
        rebuild()
    }

    private func rebuild() {
        let built = FDConvDisplayRows.rows(of: store.tree, conversationId: conversationId, emptyMessage: String(localized: "Empty message."), attachmentData: attachmentData)
        baseRows = built.messages
        baseAttachments = built.attachments
        tail.removeAll { pending[$0.objectId] == nil }
        tailAttachments = tailAttachments.filter { pending[$0.key] != nil }
        show()
    }

    private func show(sent: Row? = nil) {
        session?.showRows(baseRows + tail, attachments: baseAttachments.merging(tailAttachments) { _, added in added }, sent: sent)
    }

    private func notify() { session?.notifyMessagesDidChange() }

    private func attachmentData(_ name: String) -> Data? {
        if let cached = attachmentCache[name] { return cached }
        let data = store.attachmentData(name)
        if let data { attachmentCache[name] = data }
        return data
    }

    private func newRow(_ role: Row.Role, id: String = FDConvStore.newId()) -> Row {
        FDConvDisplayRows.makeRow(id: id, conversationId: conversationId, role: role, creation: Date())
    }

    private static func onMain(_ work: @escaping () -> Void) {
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
    }

    // MARK: Rows Other Features Add

    /// `appendNewMessage` on this path: a row in memory. A hint or system row is written to the file at once (inside a
    /// send, under the send's last record); a user or assistant row when `save()` is called, as today's callers do once
    /// they have filled it in.
    func appendRow(role: Row.Role, _ block: Storage.MessageMakeInitDataBlock?) -> Row {
        let row = newRow(role)
        block?(row)
        row.update(\.role, to: role)
        let fillsLater = (role == .user || role == .assistant) && !Self.hasContent(row, files: [])
        if fillsLater { fillingLock.withLock { filling[row.objectId] = (row, nil) } }
        Self.onMain { [self] in
            tail.append(row)
            switch role {
            case .hint, .system:
                write(row, files: [])
            case .user, .assistant:
                pending[row.objectId] = Pending(fillsLater: fillsLater)
            default:
                Logger.app.errorFile("[KWWK] a \(role.rawValue) row is not kept in the conversation file")
            }
            show(sent: role == .user ? row : nil)
        }
        return row
    }

    /// `addAttachments` on this path: the files of a row not in the file yet, written with it.
    func addAttachments(_ objects: [RichEditorView.Object.Attachment], to row: Row) {
        Self.onMain { [self] in
            guard pending[row.objectId] != nil else {
                return Logger.app.errorFile("[KWWK] attachments for row \(row.objectId), which is in the file already, are not kept")
            }
            pending[row.objectId]?.files += objects
            tailAttachments[row.objectId, default: []] += displayAttachments(objects, rowId: row.objectId, creation: row.creation)
            show()
        }
    }

    /// `updateAttachments` on this path: replaces the files of a row not in the file yet that have the same ids.
    func updateAttachments(_ objects: [RichEditorView.Object.Attachment], for row: Row) {
        Self.onMain { [self] in
            guard var entry = pending[row.objectId] else { return }
            for object in objects {
                if let index = entry.files.firstIndex(where: { $0.id == object.id }) { entry.files[index] = object }
            }
            pending[row.objectId] = entry
            tailAttachments[row.objectId] = displayAttachments(entry.files, rowId: row.objectId, creation: row.creation)
            show()
        }
    }

    /// `save()` on this path: writes the rows other features added that are not in the file yet, in order. A row made
    /// empty and filled in later is written once a `save()` finds it as the `save()` before left it; what each found is
    /// taken as `save()` is called, not when the main thread gets to it.
    func save() {
        let filled: Set<Row.ID> = fillingLock.withLock {
            var done: Set<Row.ID> = []
            for (id, value) in filling {
                let signature = Self.signature(of: value.row)
                if Self.hasContent(value.row, files: []), value.signature == signature { done.insert(id) } else { filling[id]?.signature = signature }
            }
            for id in done { filling[id] = nil }
            return done
        }
        Self.onMain { [self] in
            for row in tail {
                guard let entry = pending[row.objectId] else { continue }
                if entry.fillsLater { guard filled.contains(row.objectId) else { continue } } else { guard Self.hasContent(row, files: entry.files) else { continue } }
                pending[row.objectId] = nil
                write(row, files: entry.files)
            }
        }
    }

    /// Delete on this path: only a system row (a template replacing the app's prompt). Deleting what the user sees is
    /// commit 7.
    func delete(_ messageIdentifier: Row.ID) {
        guard let row = session?.message(for: messageIdentifier), row.role == .system, store.tree.entry(id: messageIdentifier) != nil else {
            return Self.notYet("delete")
        }
        do { try store.erase([messageIdentifier]) } catch {
            Logger.app.errorFile("[KWWK] cannot erase \(messageIdentifier): \(error)")
        }
        rebuild()
    }

    /// Retry, edit, delete after, previous versions: commit 7.
    static func notYet(_ action: String) {
        Logger.app.infoFile("[KWWK] \(action) is not on the 6.0 path yet (commit 7); nothing was changed")
    }

    private static func hasContent(_ row: Row, files: [RichEditorView.Object.Attachment]) -> Bool {
        !row.document.isEmpty || !row.reasoningContent.isEmpty || !files.isEmpty
    }

    private static func signature(of row: Row) -> String {
        "\(row.document.count):\(row.reasoningContent.count):\(row.document.hashValue):\(row.reasoningContent.hashValue)"
    }

    /// A row other features added, as its record: under the send's last record during a send, otherwise under the active
    /// leaf.
    private func write(_ row: Row, files: [RichEditorView.Object.Attachment]) {
        let ms = Self.now()
        let body: ConversationEntryBody
        switch row.role {
        case .hint:
            body = .custom(customType: ConversationFileFormat.CustomType.hint, data: .object(["text": .string(row.document)]))
        case .system:
            body = .message(.system(PISystemMessage(content: .text(row.document), timestamp: ms)))
        case .user:
            let blocks = files.compactMap(attachmentBlock) + [.text(PITextContent(text: row.document))]
            body = .message(.user(PIUserMessage(content: .blocks(blocks), timestamp: ms)))
        case .assistant:
            var content: [PIContentBlock] = []
            if !row.reasoningContent.isEmpty { content.append(.thinking(PIThinkingContent(thinking: row.reasoningContent))) }
            if !row.document.isEmpty { content.append(.text(PITextContent(text: row.document))) }
            let error = ReplyErrorDocument.description(in: row.document)
            body = .message(.assistant(PIAssistantMessage(
                content: content, api: "", provider: "", model: "", stopReason: error == nil ? "stop" : "error", errorMessage: error, timestamp: ms,
            )))
        default:
            return
        }
        append(FDConvStore.Record(id: row.objectId, parentId: nextParent, body: body), in: turn)
    }

    // MARK: Writing

    private var nextParent: String? { turn.map(\.parentId) ?? store.activeLeafId }

    /// Appends a record of a send (`turn`) under the send's last record (and makes it the last), keeping the select rule
    /// for the end of the send; outside a send (nil) under the given parent with the rule applied.
    @discardableResult
    private func append(_ record: FDConvStore.Record, in turn: Turn?) -> Bool {
        do {
            try appendOrThrow(record, in: turn)
            return true
        } catch {
            Logger.app.errorFile("[KWWK] cannot write record \(record.id) of conversation \(conversationId): \(error)")
            return false
        }
    }

    private func appendOrThrow(_ record: FDConvStore.Record, in turn: Turn?) throws {
        try store.append(record, keepingLastLineOnActiveBranch: turn == nil)
        turn?.parentId = record.id
    }

    private static func now() -> Int64 { ConversationTimestamp.milliseconds(of: Date()) }

    /// An editor attachment as the user record's block, its bytes in the package, as the converter writes a row's. Nil
    /// (logged) when the bytes cannot be stored.
    private func attachmentBlock(_ attachment: RichEditorView.Object.Attachment) -> PIContentBlock? {
        do {
            return try storedAttachmentBlock(attachment)
        } catch {
            Logger.app.errorFile("[KWWK] cannot store attachment \(attachment.name): \(error)")
            return nil
        }
    }

    private func storedAttachmentBlock(_ attachment: RichEditorView.Object.Attachment) throws -> PIContentBlock {
        let preview = try store.storeAttachment(attachment.previewImage, type: ConversationAttachmentFile.detectType(attachment.previewImage))
        let suffix = attachment.storageSuffix.nilIfEmpty
        let description = attachment.textRepresentation.nilIfEmpty
        let id = attachment.id.uuidString
        switch attachment.type {
        case .image:
            let type = ConversationAttachmentFile.detectType(attachment.imageRepresentation)
            let fd = BlockFD(
                file: try store.storeAttachment(attachment.imageRepresentation, type: type), preview: preview, name: attachment.name,
                bytes: Int64(attachment.imageRepresentation.count), description: description, id: id, storageSuffix: suffix,
            )
            return .image(PIImageContent(data: "", mimeType: type.mimeType, fd: fd))
        case .audio:
            let type = ConversationAttachmentFile.detectType(attachment.imageRepresentation, preferAudio: true)
            let fd = BlockFD(
                kind: "audio", file: try store.storeAttachment(attachment.imageRepresentation, type: type), preview: preview, name: attachment.name,
                bytes: Int64(attachment.imageRepresentation.count), description: description, id: id, storageSuffix: suffix,
            )
            return .text(PITextContent(text: "", fd: fd))
        case .text:
            let fd = BlockFD(
                kind: "document", file: try store.storeAttachment(Data(attachment.textRepresentation.utf8), type: ConversationAttachmentFile.text),
                preview: preview, name: attachment.name, id: id, storageSuffix: suffix,
            )
            return .text(PITextContent(text: "", fd: fd))
        }
    }

    /// Editor attachments as the rows the view shows, as `addAttachments` makes them today.
    private func displayAttachments(_ objects: [RichEditorView.Object.Attachment], rowId: String, creation: Date) -> [Attachment] {
        objects.map { object in
            FDConvDisplayRows.makeAttachment(
                id: object.id.uuidString, messageId: rowId, type: object.type.rawValue, name: object.name, previewImageData: object.previewImage,
                imageRepresentation: object.imageRepresentation, representedDocument: object.textRepresentation, storageSuffix: object.storageSuffix,
                creation: creation,
            )
        }
    }

    // MARK: Sending

    /// `doInfere` on this path: stops a send in progress, then sends `object` to `modelID` in the session's task
    /// (`currentTask`, which Stop and the background expiry cancel; cancelling it aborts the agent). Sends never overlap:
    /// the new send's task is the session's `currentTask` at once (so Stop, and a send right after it, see it before it
    /// starts), it stops the send before it and starts when that one has ended, as a send that came after the earlier
    /// one had started always did. A model the 6.0 path cannot run (one that makes images) is refused here, before
    /// anything is written.
    func send(modelID: ModelManager.ModelIdentifier, object: RichEditorView.Object, completion: @escaping () -> Void) {
        assert(Thread.isMainThread)
        guard let session else { return }
        if KWWKModelRegistry.unsupported(modelID) == .generatesImages {
            Logger.app.infoFile("[KWWK] refused a send in \(conversationId) to \(ModelManager.shared.modelName(identifier: modelID)), which makes images")
            Self.presentUnsupportedModelNotice()
            completion()
            return
        }
        session.resendsLastMessageOnNextSend = false
        let previous = session.currentTask
        previous?.cancel()
        let sendId = UUID()
        latestSendId = sendId
        session.currentTask = Task { @MainActor [weak self, weak session] in
            if let previous {
                Logger.app.infoFile("[KWWK] a send in \(String(describing: session?.id)) waits for the one before it to stop")
                await previous.value
            }
            guard let self, let session else { return }
            var backgroundTask: UIBackgroundTaskIdentifier = .invalid
            if Task.isCancelled {
                // Stopped (or followed by another send) before it started: nothing was written or sent; the message
                // goes back to the composer, as one that could not be written does.
                Logger.app.infoFile("[KWWK] a send in \(conversationId) was stopped before it started; nothing was written")
                restoreComposer(with: object)
            } else {
                Logger.app.infoFile("[KWWK] send in \(conversationId) to \(ModelManager.shared.modelName(identifier: modelID))")
                backgroundTask = UIApplication.shared.beginBackgroundTask { [weak session] in
                    Logger.app.errorFile("background task expired for conversation: \(session?.id.description ?? "unknown")")
                    session?.currentTask?.cancel()
                    UIApplication.shared.endBackgroundTask(backgroundTask)
                    backgroundTask = .invalid
                }
                ConversationSessionManager.shared.markSessionExecuting(conversationId)
                session.showActivity()
                notify()
                await perform(modelID: modelID, object: object)
            }
            if latestSendId == sendId {
                session.currentTask = nil
                latestSendId = nil
            }
            ConversationSessionManager.shared.markSessionCompleted(conversationId)
            ConversationSessionManager.shared.resolvePendingRefresh(for: conversationId)
            completion()
            if backgroundTask != .invalid {
                UIApplication.shared.endBackgroundTask(backgroundTask)
                backgroundTask = .invalid
            }
        }
    }

    @MainActor
    private func perform(modelID: ModelManager.ModelIdentifier, object: RichEditorView.Object) async {
        guard let session else { return }
        let turn = Turn(modelID: modelID)
        turn.parentId = store.activeLeafId
        self.turn = turn
        UIApplication.shared.isIdleTimerDisabled = true
        var ran = false
        var unsaved: UnsavedMessage?
        do {
            ran = try await run(turn, object: object, session: session)
        } catch is InferenceUserCancellationError {
            turn.cancelled = true
        } catch is CancellationError {
            turn.cancelled = true
        } catch let error as UnsavedMessage {
            Logger.app.errorFile("[KWWK] the message was not sent, it could not be written: \(error.underlying)")
            unsaved = error
        } catch {
            Logger.app.errorFile("[KWWK] send failed: \(error)")
            turn.failed = true
            // What arrived of the reply first, then the error, as for an error the model sends (`endReply`).
            if let live = turn.live {
                interrupt(live, turn: turn)
                turn.live = nil
            }
            writeError(error.localizedDescription, turn: turn, reply: nil)
        }
        if let live = turn.live {
            // The run ended without the reply's end (it should not): what arrived is kept.
            interrupt(live, turn: turn)
            turn.live = nil
        }
        if let summary = turn.summary, KWWKToolBridge.reachedRoundLimit(summary) { appendHint(KWWKToolBridge.roundLimitHint) }
        if turn.generatedImage { appendHint(Self.unsupportedModelNotice) }
        if turn.cancelled { appendHint(InferenceUserCancellationError().localizedDescription) }
        do { try store.keepLastLineOnActiveBranch() } catch {
            Logger.app.errorFile("[KWWK] cannot keep the last line on the active branch: \(error)")
        }
        turn.ended = true
        if self.turn === turn { self.turn = nil }
        session.stopThinkingForAll()
        rebuild()
        if let unsaved { showUnsaved(unsaved, object: object) }
        UIApplication.shared.isIdleTimerDisabled = false
        Logger.app.infoFile("[KWWK] send done in \(conversationId)\(turn.cancelled ? " (stopped)" : "")\(turn.failed ? " (failed)" : "")")
        if ran, !turn.cancelled, !turn.failed, !Task.isCancelled, session.shouldAutoRename { await session.updateTitleAndIcon() }
        session.endActivity()
    }

    private func appendHint(_ text: String) {
        _ = session?.appendNewMessage(role: .hint) { $0.update(\.document, to: text) }
    }

    /// The user's message or one of its files could not be written (the disk is full, say): nothing was sent.
    struct UnsavedMessage: LocalizedError {
        let underlying: Error
        var errorDescription: String? { underlying.localizedDescription }
    }

    /// A message that could not be written, as today shows a send that failed: a red error row (in memory only: the file
    /// cannot take it), and the message back in the composer (`restoreComposer`).
    private func showUnsaved(_ error: UnsavedMessage, object: RichEditorView.Object) {
        let row = newRow(.assistant)
        row.update(\.document, to: ReplyErrorDocument.document(for: error.localizedDescription))
        tail.append(row)
        show()
        restoreComposer(with: object)
    }

    /// Puts a message that was not sent back in the composer when it is empty (it was cleared as the message went),
    /// through the composer's own restore (`RefreshRichEditor`, as Shortcuts fill it). A new message there stays.
    private func restoreComposer(with object: RichEditorView.Object) {
        let id = conversationId
        DispatchQueue.main.async {
            let current = ConversationManager.shared.getRichEditorObject(identifier: id)
            guard (current?.hasEmptyContent ?? true) || current?.text == object.text else {
                return Logger.app.infoFile("[KWWK] the composer holds a new message; the one not sent stays out of it")
            }
            ConversationManager.shared.setRichEditorObject(identifier: id, object)
            NotificationCenter.default.post(name: NSNotification.Name("RefreshRichEditor"), object: id)
        }
    }

    private func checkCancelled() throws {
        if Task.isCancelled { throw InferenceUserCancellationError() }
    }

    /// The send itself; true when the agent ran.
    @MainActor
    private func run(_ turn: Turn, object: RichEditorView.Object, session: ConversationSession) async throws -> Bool {
        let modelID = turn.modelID
        let manager = ModelManager.shared
        let capabilities = manager.modelCapabilities(identifier: modelID)
        let modelWillExecuteTools = if case let .bool(value) = object.options[.tools] { value } else { false }
        let placement = ConversationSystemPromptBuilder.contextPlacement(for: modelID)
        let dependencies = ConversationSystemPromptBuilder.Dependencies.live()

        try checkCancelled()
        session.showActivity()
        let sentTimestamp = Date().promptDateTime()
        let attachments = object.attachments.map(ConversationSession.withSendableImage)
        try writeUserMessage(object.text, attachments: attachments, timestamp: sentTimestamp, placement: placement, dependencies: dependencies, turn: turn)
        session.applyFallbackTitleIfNeeded()

        try checkCancelled()
        await session.noteImagesRequiringVisualInput(attachments, modelCapabilities: capabilities)
        if !attachments.isEmpty { session.showActivity(String(localized: "Processing Attachments")) }
        try await session.prepareMCPServersBeforeRun(checkingCancellation: { [self] in try checkCancelled() })

        guard let model = KWWKModelRegistry.model(for: modelID) else { throw NSError.localized(String(localized: "Model not found.")) }

        let toolSet: ModelToolSet = modelWillExecuteTools ? await ModelToolsManager.shared.makeToolSet() : .empty
        let bridge = KWWKToolBridge(
            toolSet: toolSet, context: ModelToolContext(session: session, row: nil), capabilities: capabilities, gate: session.toolApprovalGate,
            progress: { [weak session] in session?.showActivity($0) },
        )
        turn.bridge = bridge
        var sections: [String: String] = [:]
        if let runtime = dependencies.runtimeSystemInfoProvider?(manager.modelName(identifier: modelID)), runtime.nilIfEmpty != nil {
            sections[KWWKProjectionBridge.SystemSection.runtimeInfo] = runtime
        }
        if modelWillExecuteTools { sections[KWWKProjectionBridge.SystemSection.toolGuidance] = ConversationSystemPromptBuilder.toolGuidance }
        if placement == .systemMessages, let stamp = sentTimestamp.nilIfEmpty.flatMap({ dependencies.messageTimestampProvider?($0).nilIfEmpty }) {
            sections[KWWKProjectionBridge.SystemSection.timestamp] = stamp
        }
        let tools = KWWKToolConversion.tools(from: bridge.definitions ?? [])
        writeSystemRecordIfChanged(sections: sections, tools: tools, turn: turn)
        try checkCancelled()

        let projection = KWWKProjectionBridge(
            target: model, capabilities: capabilities, placement: placement, includeDynamicSystemInfo: manager.includeDynamicSystemInfo,
            tools: bridge.definitions, attachmentData: { [store] in store.attachmentData($0) },
        )
        let tree = store.tree
        let output = await Task.detached { await projection.convert(tree) }.value
        let cloudModels = manager.cloudModel(identifier: modelID).map { [$0] } ?? []
        let registry = await KWWKModelRegistry.registry(cloudModels: cloudModels, tools: bridge.definitions, client: httpClient, manager: manager) { [weak turn] signal in
            guard case .generatedImage = signal else { return }
            Task { @MainActor in turn?.generatedImage = true }
        }
        var options = KWWKModelFactory.agentOptions(
            model: model, capabilities: capabilities, registry: registry, systemPrompt: output.systemPrompt, messages: output.messages, tools: [],
        )
        bridge.install(into: &options)
        let agent = Agent(options: options)
        let unsubscribe = agent.subscribe { [weak self] event, _ in await self?.receive(event, turn: turn) }
        defer { unsubscribe() }
        try checkCancelled()
        session.showActivity()
        try await withTaskCancellationHandler {
            try await Self.runAgent(agent)
        } onCancel: {
            agent.abort()
        }
        return true
    }

    /// The user's message: its files in the package, the context block holding the timestamp prefix it is sent with (when
    /// the context goes in the user message), its text, and the timestamp in `fd.promptTimestamp` as today's row keeps it.
    /// Throws `UnsavedMessage`, before the record is written, when a file cannot be stored, and when the record cannot be
    /// written: the send then stops (`showUnsaved`).
    private func writeUserMessage(
        _ text: String, attachments: [RichEditorView.Object.Attachment], timestamp: String, placement: ConversationSystemPromptBuilder.ContextPlacement,
        dependencies: ConversationSystemPromptBuilder.Dependencies, turn: Turn,
    ) throws {
        var blocks: [PIContentBlock]
        do { blocks = try attachments.map(storedAttachmentBlock) } catch { throw UnsavedMessage(underlying: error) }
        if placement == .finalUserMessage, let stamp = timestamp.nilIfEmpty.flatMap({ dependencies.messageTimestampProvider?($0).nilIfEmpty }) {
            let context = ConversationSystemPromptBuilder.contextSection([stamp])
            blocks.append(.text(PITextContent(text: context, fd: BlockFD(kind: KWWKProjectionBridge.contextBlockKind))))
        }
        blocks.append(.text(PITextContent(text: text)))
        let row = newRow(.user)
        row.update(\.document, to: text)
        session?.recordPromptTimestamp(timestamp, on: row)
        let message = PIUserMessage(content: .blocks(blocks), timestamp: Self.now(), fd: MessageFD(promptTimestamp: timestamp.nilIfEmpty))
        do { try appendOrThrow(FDConvStore.Record(id: row.objectId, parentId: turn.parentId, body: .message(.user(message))), in: turn) } catch {
            throw UnsavedMessage(underlying: error)
        }
        tail.append(row)
        if !attachments.isEmpty { tailAttachments[row.objectId] = displayAttachments(attachments, rowId: row.objectId, creation: row.creation) }
        show(sent: row)
    }

    /// One system record when the sections or the tools of this request differ from what the file holds on the branch
    /// (mapping v6): the sections that changed (null for one no longer sent) and the tools added and removed.
    private func writeSystemRecordIfChanged(sections: [String: String], tools: [KWWKAI.Tool], turn: Turn) {
        var recorded: [String: String] = [:]
        var declarations: [KWWKAI.Message] = []
        for message in store.tree.projection().messages where message["role"]?.stringValue == "system" {
            for (key, value) in message["sections"]?.objectValue ?? [:] {
                if let text = value.stringValue { recorded[key] = text } else if value.isNull { recorded.removeValue(forKey: key) }
            }
            let added = (message["toolsAdded"]?.arrayValue ?? []).compactMap(KWWKToolConversion.tool(fromRecord:))
            let removed = (message["toolsRemoved"]?.arrayValue ?? []).compactMap { $0.stringValue ?? $0["name"]?.stringValue }
            if !added.isEmpty || !removed.isEmpty { declarations.append(.system(KWWKAI.SystemMessage(toolsAdded: added, toolsRemoved: removed, timestamp: 0))) }
        }
        let toolChanges = TranscriptTools.changes(from: TranscriptTools.currentTools(in: declarations), to: tools)
        var changed: [String: ConversationJSON] = [:]
        for key in Set(recorded.keys).union(sections.keys) where recorded[key] != sections[key] {
            changed[key] = sections[key].map(ConversationJSON.string) ?? .null
        }
        guard !changed.isEmpty || !toolChanges.isEmpty else { return }
        let system = PISystemMessage(
            content: .text(""), sections: changed.isEmpty ? nil : changed,
            toolsAdded: toolChanges.toolsAdded.isEmpty ? nil : toolChanges.toolsAdded.map(KWWKToolConversion.record(of:)),
            toolsRemoved: toolChanges.toolsRemoved.isEmpty ? nil : toolChanges.toolsRemoved.map(ConversationJSON.string),
            timestamp: Self.now(),
        )
        append(FDConvStore.Record(parentId: turn.parentId, body: .message(.system(system))), in: turn)
    }

    // MARK: Events

    /// An event of the agent run for `turn` (the turn the run was started for, never whatever send is current).
    @MainActor
    private func receive(_ event: AgentEvent, turn: Turn) {
        guard !turn.ended, let session else { return }
        switch event {
        case .turnStart:
            session.showActivity()
        case let .messageStart(.assistant(message)):
            startReply(message, turn: turn)
        case let .messageUpdate(message, _):
            if turn.live == nil { startReply(message, turn: turn) }
            if let live = turn.live { update(live, with: message) }
        case let .messageEnd(message):
            switch message {
            case let .assistant(reply): endReply(reply, turn: turn)
            case let .toolResult(result): endToolResult(result, turn: turn)
            case let .system(system): endToolDeclaration(system, turn: turn)
            case .user: break
            }
        case .streamRewind:
            guard let live = turn.live else { return }
            // kwwk retries the request: the half received is dropped from the screen and never written. The reply goes on
            // in the same row when kwwk asks again (`startReply`), and a record written for it as the app went to the
            // background stays with it, to be replaced in place when the reply ends (or erased, see `interrupt`).
            session.stopThinking(for: live.row.objectId)
            live.row.update(\.document, to: "")
            live.row.update(\.reasoningContent, to: "")
            live.row.update(\.thinkingDuration, to: 0)
            live.partial = nil
            live.shownCount = 0
            notify()
        case let .toolExecutionStart(id, name, args):
            startTool(id: id, name: name, args: args, turn: turn)
        case let .toolExecutionEnd(id, _, _, _):
            guard let row = turn.toolRows[id], let outcome = turn.bridge?.outcome(for: id) else { return }
            var status = row.toolStatus
            status.state = outcome.state
            status.message = outcome.message
            row.update(\.toolStatus, to: status)
            notify()
        case let .agentEnd(_, summary):
            turn.summary = summary
        default:
            break
        }
    }

    private func startReply(_ message: KWWKAI.AssistantMessage, turn: Turn) {
        if let live = turn.live {
            guard let partial = live.partial, Self.hasReceived(partial) else {
                // kwwk asks again after `streamRewind`: the same reply, in the same row, with the record written for it as
                // the app went to the background (`interruptedId`), which its end replaces in place.
                update(live, with: message)
                return
            }
            // A reply that never ended (a run that failed mid-stream): what arrived is kept.
            interrupt(live, turn: turn)
        }
        let row = newRow(.assistant)
        session?.encodeAdditionalInfoAndAttachToMessage(row, dic: [FDConvDisplayRows.Key.modelId: turn.modelID])
        let live = Live(row: row)
        turn.live = live
        tail.append(row)
        show()
        update(live, with: message)
    }

    private func update(_ live: Live, with message: KWWKAI.AssistantMessage) {
        live.partial = message
        let text = Self.text(of: message.content)
        let thinking = Self.thinking(of: message.content)
        let row = live.row
        if row.document != text { row.update(\.document, to: text) }
        if row.reasoningContent != thinking { row.update(\.reasoningContent, to: thinking) }
        let count = text.count + thinking.count
        let delta = count - live.shownCount
        live.shownCount = count
        if delta > 0 {
            session?.recordVisibleProgress()
            ConversationSessionManager.shared.countIncomingTokensFromAnyThread(delta)
        }
        if message.content.contains(where: { if case .toolCall = $0 { true } else { false } }) { session?.showActivity() }
        if !text.isEmpty { session?.stopThinking(for: row.objectId) } else if !thinking.isEmpty { session?.startThinking(for: row.objectId) }
        notify()
    }

    /// A reply ended: written as it is (a reply that finished), as received (stopped or failed), or not at all (nothing
    /// received; kwwk's own round-limit reply).
    private func endReply(_ reply: KWWKAI.AssistantMessage, turn: Turn) {
        let live = turn.live
        turn.live = nil
        let earlier = live?.partial
        if let live {
            update(live, with: reply)
            session?.stopThinking(for: live.row.objectId)
        }
        if KWWKToolBridge.isRoundLimitReply(.assistant(reply)) {
            dropRow(live?.row)
            return
        }
        switch reply.stopReason {
        case .aborted:
            turn.cancelled = true
            if let live { interrupt(live, turn: turn, final: Self.hasReceived(reply) ? reply : earlier) }
        case .error:
            turn.failed = true
            if let live { interrupt(live, turn: turn, final: Self.hasReceived(reply) ? reply : earlier) }
            let description = (reply.errorMessage ?? "").trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? String(localized: "Unknown Error")
            if ChatServiceBridgeProvider.isPrivateCloudComputeFailureText(reply) {
                appendHint(description)
            } else {
                writeError(description, turn: turn, reply: reply)
            }
        case .stop, .toolUse, .length:
            let hasCalls = reply.content.contains { if case .toolCall = $0 { true } else { false } }
            guard Self.hasReceived(reply) || hasCalls else {
                if let live { interrupt(live, turn: turn, final: reply) }
                // Today: an empty reply right after tool results ends the turn; any other is an error.
                if !turn.followsToolResults {
                    turn.failed = true
                    writeError(String(localized: "No response from model."), turn: turn, reply: reply)
                }
                return
            }
            let row = live?.row ?? newRow(.assistant)
            if live == nil { tail.append(row) }
            writeReply(reply, row: row, interruptedId: live?.interruptedId, hasCalls: hasCalls, turn: turn)
            turn.followsToolResults = false
        }
        show()
    }

    /// A reply that finished: its thinking, its text with today's references resolved, its calls; a reply with only
    /// thinking gets today's text ("Thinking finished without output any content."), kept as a placeholder when calls
    /// follow. Replaces the record written when the app went to the background.
    private func writeReply(_ reply: KWWKAI.AssistantMessage, row: Row, interruptedId: String?, hasCalls: Bool, turn: Turn) {
        let links = session?.linkedContents.mapValues(\.absoluteString) ?? [:]
        var content: [PIContentBlock] = []
        var callIndex = 0
        let group = hasCalls ? UUID().uuidString : nil
        for block in reply.content {
            switch block {
            case let .thinking(thinking):
                content.append(.thinking(PIThinkingContent(thinking: thinking.thinking, thinkingSignature: thinking.thinkingSignature, redacted: thinking.redacted)))
            case let .text(text):
                content.append(.text(PITextContent(text: ConversationSession.resolveReferences(in: text.text, with: links), textSignature: text.textSignature)))
            case let .toolCall(call):
                let arguments = call.unparsedArguments ?? KWWKToolBridge.text(of: call.arguments)
                var extraFields: ConversationJSON?
                if let signature = call.thoughtSignature, let parsed = try? ConversationJSON.parse(signature) { extraFields = .object(["extra_content": parsed]) }
                content.append(.toolCall(PIToolCallContent(
                    id: call.id, name: call.name, arguments: KWWKToolConversion.conversationJSON(call.arguments),
                    argumentsError: call.unparsedArguments, fd: BlockFD(argumentsText: arguments, extraFields: extraFields),
                )))
                turn.calls[call.id] = (group, callIndex, arguments)
                callIndex += 1
            case .fallback:
                continue
            }
        }
        let text = Self.text(of: content)
        let thinking = Self.thinking(of: content)
        var placeholder: String?
        if !thinking.isEmpty, text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let finished = String(localized: "Thinking finished without output any content.")
            if hasCalls { placeholder = finished } else { content.append(.text(PITextContent(text: finished))) }
        }
        let thinkingMs = row.thinkingDuration > 0 ? Int64((row.thinkingDuration * 1000).rounded()) : nil
        let fd = MessageFD(modelId: turn.modelID, thinkingMs: thinkingMs, placeholder: placeholder, toolCallGroup: group)
        let message = PIAssistantMessage(
            content: content, api: reply.api, provider: reply.provider, model: reply.model, usage: Self.usage(reply.usage),
            stopReason: reply.stopReason.rawValue, timestamp: Self.now(), fd: fd,
        )
        if let interruptedId {
            do {
                try store.replaceInterruptedReply(interruptedId, with: message, id: row.objectId)
                turn.parentId = row.objectId
            } catch {
                Logger.app.errorFile("[KWWK] cannot replace the interrupted reply \(interruptedId): \(error)")
                append(FDConvStore.Record(id: row.objectId, parentId: turn.parentId, body: .message(.assistant(message))), in: turn)
            }
        } else {
            append(FDConvStore.Record(id: row.objectId, parentId: turn.parentId, body: .message(.assistant(message))), in: turn)
        }
        // The row as the file shows it: a reply that only called tools shows nothing.
        let shownText = Self.text(of: content)
        if let placeholder {
            row.update(\.document, to: placeholder)
            session?.markDocumentAsPlaceholder(row)
        } else if shownText.isEmpty, thinking.isEmpty {
            dropRow(row)
        } else {
            row.update(\.document, to: shownText)
        }
        if let group { session?.markToolCallGroup(group, on: row) }
    }

    /// What arrived of a reply that stopped early, as one record with stop reason "aborted" (its text and thinking exactly
    /// as received; calls that had not finished are left out). Replaces the record written when the app went to the
    /// background, so there is one.
    private func interrupt(_ live: Live, turn: Turn, final: KWWKAI.AssistantMessage? = nil) {
        guard let received = final ?? live.partial, Self.hasReceived(received) else {
            dropRow(live.row)
            if let stale = live.interruptedId {
                // What was written as the app went to the background was dropped when kwwk asked again (`streamRewind`),
                // and nothing came after: that half is not kept either. The send goes on below the turn's last record.
                do { try store.erase([stale]) } catch {
                    Logger.app.errorFile("[KWWK] cannot erase the reply written before kwwk asked again: \(error)")
                }
                live.interruptedId = nil
            }
            return
        }
        let message = Self.interrupted(received, modelID: turn.modelID, thinkingDuration: live.row.thinkingDuration)
        do {
            if let interruptedId = live.interruptedId {
                try store.replaceInterruptedReply(interruptedId, with: message, id: live.row.objectId)
            } else {
                try store.appendInterruptedReply(message, parentId: turn.parentId, id: live.row.objectId)
            }
            live.interruptedId = nil
            turn.parentId = live.row.objectId
        } catch {
            Logger.app.errorFile("[KWWK] cannot write the interrupted reply: \(error)")
        }
    }

    /// The app went to the background mid-reply: what arrived so far, written now as one interrupted record (the app may
    /// not come back). Written again in its place if it goes to the background again; replaced when the reply ends.
    private func writeReplyReceivedSoFar() {
        guard let turn, let live = turn.live, let partial = live.partial, Self.hasReceived(partial) else { return }
        let message = Self.interrupted(partial, modelID: turn.modelID, thinkingDuration: live.row.thinkingDuration)
        do {
            let id = FDConvStore.newId()
            if let previous = live.interruptedId {
                try store.replaceInterruptedReply(previous, with: message, id: id)
            } else {
                try store.appendInterruptedReply(message, parentId: turn.parentId, id: id)
            }
            live.interruptedId = id
            Logger.app.infoFile("[KWWK] wrote the reply received so far as the app went to the background")
        } catch {
            Logger.app.errorFile("[KWWK] cannot write the reply received so far: \(error)")
        }
    }

    private static func interrupted(_ reply: KWWKAI.AssistantMessage, modelID: ModelManager.ModelIdentifier, thinkingDuration: TimeInterval) -> PIAssistantMessage {
        var content: [PIContentBlock] = []
        for block in reply.content {
            switch block {
            case let .thinking(thinking) where !thinking.thinking.isEmpty:
                content.append(.thinking(PIThinkingContent(thinking: thinking.thinking, thinkingSignature: thinking.thinkingSignature, redacted: thinking.redacted)))
            case let .text(text) where !text.text.isEmpty:
                content.append(.text(PITextContent(text: text.text, textSignature: text.textSignature)))
            default:
                continue
            }
        }
        let thinkingMs = thinkingDuration > 0 ? Int64((thinkingDuration * 1000).rounded()) : nil
        // Only thinking arrived: the row shows today's text for it (`finalizeInterruptedReasoning`), the content stays as
        // received.
        let onlyThinking = !thinking(of: content).isEmpty && text(of: content).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let placeholder = onlyThinking ? String(localized: "Thinking finished without output any content.") : nil
        return PIAssistantMessage(
            content: content, api: reply.api, provider: reply.provider, model: reply.model, usage: usage(reply.usage),
            stopReason: FDConvStore.interruptedStopReason, timestamp: now(), fd: MessageFD(modelId: modelID, thinkingMs: thinkingMs, placeholder: placeholder),
        )
    }

    /// Today's error reply (`ReplyErrorDocument`): stop reason "error", the description in `errorMessage`.
    private func writeError(_ description: String, turn: Turn, reply: KWWKAI.AssistantMessage?) {
        let document = ReplyErrorDocument.document(for: description)
        let row = newRow(.assistant)
        row.update(\.document, to: document)
        let message = PIAssistantMessage(
            content: [.text(PITextContent(text: document))], api: reply?.api ?? "", provider: reply?.provider ?? "", model: reply?.model ?? "",
            stopReason: "error", errorMessage: description, timestamp: Self.now(), fd: MessageFD(modelId: turn.modelID),
        )
        session?.encodeAdditionalInfoAndAttachToMessage(row, dic: [FDConvDisplayRows.Key.modelId: turn.modelID])
        append(FDConvStore.Record(id: row.objectId, parentId: turn.parentId, body: .message(.assistant(message))), in: turn)
        tail.append(row)
        show()
    }

    private func dropRow(_ row: Row?) {
        guard let row else { return }
        session?.stopThinking(for: row.objectId)
        tail.removeAll { $0 === row }
    }

    // MARK: Tools

    private func startTool(id: String, name: String, args: JSONValue, turn: Turn) {
        let interfaceName = turn.bridge?.tool(named: name)?.interfaceName ?? name
        session?.showActivity(String(localized: "Utilizing tool: \(interfaceName)"))
        let row = turn.toolRows[id] ?? newRow(.toolHint)
        if turn.toolRows[id] == nil {
            turn.toolRows[id] = row
            tail.append(row)
        }
        let call = turn.calls[id]
        if let session {
            let request = ToolRequest(id: id, name: name, args: call?.arguments ?? KWWKToolBridge.text(of: args))
            if let group = call?.group {
                session.recordToolCall(request, group: group, index: call?.index ?? 0, on: row)
            } else {
                session.encodeToolRequestAndAttachToToolMessage(request, message: row)
            }
        }
        row.update(\.toolStatus, to: .init(name: interfaceName, state: ToolCallState.running, message: ""))
        show()
        session?.hideActivity()
    }

    /// A call's result, written as today's tool row keeps it (`Outcome.modelText`, the row's text and state in
    /// `details.fd`), then the files the call returned in a holder record after it. A call kwwk never ran after a stop
    /// (`notRun`) gets no record, as it gets no row today.
    private func endToolResult(_ result: KWWKAI.ToolResultMessage, turn: Turn) {
        let outcome = turn.bridge?.outcome(for: result.toolCallId)
        if outcome?.kind == .notRun {
            dropRow(turn.toolRows.removeValue(forKey: result.toolCallId))
            show()
            return
        }
        if turn.toolRows[result.toolCallId] == nil { startTool(id: result.toolCallId, name: result.toolName, args: .object([:]), turn: turn) }
        guard let row = turn.toolRows[result.toolCallId] else { return }
        let interfaceName = outcome?.interfaceName ?? turn.bridge?.tool(named: result.toolName)?.interfaceName
        let shownName = interfaceName ?? result.toolName
        let modelText = outcome?.modelText ?? Self.text(of: result.content)
        let message = outcome?.message ?? modelText
        let state = outcome?.state ?? (result.isError ? ToolCallState.failed : ToolCallState.succeeded)
        let details: ConversationJSON = .object(["fd": .object(["displayText": .string(message), "state": .int(Int64(state))])])
        let record = PIToolResultMessage(
            toolCallId: result.toolCallId, toolName: shownName, content: [.text(PITextContent(text: modelText))], details: details,
            isError: outcome?.isError ?? result.isError, timestamp: Self.now(),
        )
        append(FDConvStore.Record(id: row.objectId, parentId: turn.parentId, body: .message(.toolResult(record))), in: turn)
        row.update(\.toolStatus, to: .init(name: shownName, state: state, message: message))
        if modelText != message { session?.recordModelOutput(modelText, on: row) }
        if let outcome, !outcome.attachments.isEmpty {
            writeHolder(outcome.attachments, tool: shownName, group: turn.calls[result.toolCallId]?.group, turn: turn)
        }
        turn.followsToolResults = true
        show()
    }

    /// The files a call returned, as today's holder row keeps them: a user record of its own after the result.
    private func writeHolder(_ files: [RichEditorView.Object.Attachment], tool interfaceName: String, group: String?, turn: Turn) {
        let summary = ConversationSession.collectedAttachmentsSummary(files.count, tool: interfaceName)
        let row = newRow(.user)
        row.update(\.document, to: summary)
        session?.markAsAttachmentHolder(row)
        if let group { session?.markToolCallGroup(group, on: row) }
        let blocks = files.compactMap(attachmentBlock) + [.text(PITextContent(text: summary))]
        let message = PIUserMessage(content: .blocks(blocks), timestamp: Self.now(), fd: MessageFD(attachmentHolder: true, toolCallGroup: group))
        append(FDConvStore.Record(id: row.objectId, parentId: turn.parentId, body: .message(.user(message))), in: turn)
        tail.append(row)
        tailAttachments[row.objectId] = displayAttachments(files, rowId: row.objectId, creation: row.creation)
    }

    /// A tool declaration kwwk made itself (the file's tools did not match the request's): kept as a system record.
    private func endToolDeclaration(_ system: KWWKAI.SystemMessage, turn: Turn) {
        let added = (system.toolsAdded ?? []).map(KWWKToolConversion.record(of:))
        let removed = (system.toolsRemoved ?? []).map(ConversationJSON.string)
        guard !added.isEmpty || !removed.isEmpty else { return }
        Logger.app.infoFile("[KWWK] kwwk declared \(added.count) tools added and \(removed.count) removed")
        let record = PISystemMessage(content: .text(""), toolsAdded: added.isEmpty ? nil : added, toolsRemoved: removed.isEmpty ? nil : removed, timestamp: Self.now())
        append(FDConvStore.Record(parentId: turn.parentId, body: .message(.system(record))), in: turn)
    }

    // MARK: Helpers

    private static func hasReceived(_ reply: KWWKAI.AssistantMessage) -> Bool {
        !text(of: reply.content).isEmpty || !thinking(of: reply.content).isEmpty
    }

    static func text(of content: [KWWKAI.AssistantBlock]) -> String {
        content.compactMap { block -> String? in
            guard case let .text(text) = block else { return nil }
            return text.text
        }.joined()
    }

    static func thinking(of content: [KWWKAI.AssistantBlock]) -> String {
        content.compactMap { block -> String? in
            guard case let .thinking(thinking) = block else { return nil }
            return thinking.thinking
        }.joined()
    }

    static func text(of content: [PIContentBlock]) -> String {
        content.compactMap { block -> String? in
            guard case let .text(text) = block, text.fd?.kind == nil else { return nil }
            return text.text
        }.joined()
    }

    static func thinking(of content: [PIContentBlock]) -> String {
        content.compactMap { block -> String? in
            guard case let .thinking(thinking) = block else { return nil }
            return thinking.thinking
        }.joined()
    }

    static func text(of content: [KWWKAI.ToolResultBlock]) -> String {
        content.compactMap { block -> String? in
            guard case let .text(text) = block else { return nil }
            return text.text
        }.joined(separator: "\n")
    }

    static func usage(_ usage: KWWKAI.Usage) -> PIUsage {
        var result = PIUsage()
        result.input = Int64(usage.input)
        result.output = Int64(usage.output)
        result.cacheRead = Int64(usage.cacheRead)
        result.cacheWrite = Int64(usage.cacheWrite)
        result.totalTokens = Int64(usage.totalTokens)
        if usage.reasoning > 0 { result.reasoning = Int64(usage.reasoning) }
        return result
    }
}

extension ConversationSessionManager {
    /// `countIncomingTokens` from a caller that may not be on the main actor.
    func countIncomingTokensFromAnyThread(_ count: Int) {
        Task { @MainActor in countIncomingTokens(count) }
    }
}
