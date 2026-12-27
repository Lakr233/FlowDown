import Combine
import Foundation
import os
import Storage
import UIKit

final class ConversationSessionManager {
    typealias Session = ConversationSession
    static let shared = ConversationSessionManager()

    private var sessions: [Conversation.ID: Session] = [:]
    private let cachedConversationFileIDsLock = OSAllocatedUnfairLock<Set<String>>(initialState: [])
    private var pendingRefresh: Set<Conversation.ID> = []
    private let logger = Logger(subsystem: "wiki.qaq.flowdown", category: "ConversationSessionManager")
    let executingSessionsPublisher = CurrentValueSubject<Set<Conversation.ID>, Never>([])
    private(set) var streamingSessionTextCount = 0
    private var runningModelDownloads = 0
    private var cancellables: Set<AnyCancellable> = []

    private init() {
        ModelManager.shared.modelChangedPublisher
            .ensureMainThread()
            .map { ModelManager.ModelIdentifier.availableDefaultModel }
            .prepend(ModelManager.ModelIdentifier.availableDefaultModel)
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in self?.sessions.values.forEach { $0.updateModels() } }
            .store(in: &cancellables)
    }

    func session(for conversationID: Conversation.ID) -> Session {
        if let cached = sessions[conversationID] { return cached }
        #if DEBUG
            ConversationSession.allowedInit = conversationID
        #endif
        let newSession = Session(id: conversationID)
        sessions[conversationID] = newSession
        if newSession.engine != nil {
            cachedConversationFileIDsLock.withLock { _ = $0.insert(conversationID.lowercased()) }
        }
        return newSession
    }

    func cachedSession(for conversationID: Conversation.ID) -> Session? { sessions[conversationID] }
    var cachedSessions: [Session] { Array(sessions.values) }
    /// Thread-safe snapshot of lowercased conversation IDs that currently have an open 6.0 file session in memory.
    func cachedConversationFileIDsSnapshot() -> Set<String> { cachedConversationFileIDsLock.withLock { $0 } }
    func isSessionExecuting(_ sessionID: Conversation.ID) -> Bool { executingSessionsPublisher.value.contains(sessionID) }
    var hasExecutingSessions: Bool { !executingSessionsPublisher.value.isEmpty }

    func invalidateSession(for conversationID: Conversation.ID) {
        sessions.removeValue(forKey: conversationID)
        cachedConversationFileIDsLock.withLock { _ = $0.remove(conversationID.lowercased()) }
        pendingRefresh.remove(conversationID)
        markSessionCompleted(conversationID)
    }

    /// Cancels and closes every cached session's file engine and drops all cached sessions (used before switching
    /// data areas, erasing all data, deleting iCloud data, or resetting so no old-area file presenter writes after).
    /// `keepingDrafts`: the conversations stay (`FDConvSession.close`). One opened during a switch has no file yet, and stays.
    @MainActor
    func closeAndInvalidateAllSessions(keepingDrafts: Bool = false) {
        let cached = sessions.values.filter { $0.engine?.waitsForSwitch != true }
        for session in cached { sessions.removeValue(forKey: session.id) }
        let left = Set(sessions.keys.map { $0.lowercased() })
        cachedConversationFileIDsLock.withLock { $0.formIntersection(left) }
        pendingRefresh.removeAll()
        for session in cached {
            session.engine?.close(keepingDraft: keepingDrafts)
            session.cancelCurrentTask {}
            markSessionCompleted(session.id)
        }
    }

    private func refreshSafely(_ session: Session) {
        if session.engine != nil, session.currentTask != nil {
            // The 6.0 path: a send still ending (stopped, not done) writes its last rows; rebuilding now would drop them.
            logger.debugFile("Defer refresh for session \(SyncLog.id(session.id)) until its send ends")
            if pendingRefresh.insert(session.id).inserted { SyncLog.info("\(session.id) change from outside waits for the reply to end") }
            return
        }
        if let task = session.currentTask, !task.isCancelled {
            logger.debugFile("Defer refresh for session \(SyncLog.id(session.id)) due to active task")
            pendingRefresh.insert(session.id)
            return
        }
        session.refreshContentsFromDatabase()
    }

    /// The 6.0 path (step 3): another device wrote to the conversation's file (`FDConvSession.packageDidChange`). The
    /// rows are built again as for a change of the database rows: at once, or once the send in progress ends.
    func refreshFromFile(_ session: Session) {
        guard sessions[session.id] === session else { return }
        refreshSafely(session)
    }

    func resolvePendingRefresh(for sessionID: Conversation.ID) {
        guard pendingRefresh.remove(sessionID) != nil, let session = sessions[sessionID] else { return }
        logger.infoFile("Executing pending refresh for session \(SyncLog.id(sessionID))")
        session.refreshContentsFromDatabase()
    }

    func markSessionExecuting(_ sessionID: Conversation.ID) {
        executingSessionsPublisher.value.insert(sessionID)
        updateIdleTimer()
        Task { @MainActor in refreshLiveActivity() }
    }

    func markSessionCompleted(_ sessionID: Conversation.ID) {
        executingSessionsPublisher.value.remove(sessionID)
        sessions[sessionID]?.clearPreExecutionMessages()
        updateIdleTimer()
        Task { @MainActor in
            if executingSessionsPublisher.value.isEmpty { streamingSessionTextCount = 0 }
            refreshLiveActivity()
        }
    }

    @MainActor
    func modelDownloadDidStart() {
        runningModelDownloads += 1
        updateIdleTimer()
    }

    @MainActor
    func modelDownloadDidEnd() {
        runningModelDownloads -= 1
        updateIdleTimer()
    }

    /// The screen stays on while anything runs. The only place that sets it, so one reply that ends does not let the
    /// screen lock on another.
    private func updateIdleTimer() {
        guard Thread.isMainThread else { return DispatchQueue.main.async { self.updateIdleTimer() } }
        UIApplication.shared.isIdleTimerDisabled = hasExecutingSessions || runningModelDownloads > 0
    }

    @MainActor
    func countIncomingTokens(_ count: Int) {
        guard count > 0 else { return }
        streamingSessionTextCount += count
        refreshLiveActivity()
    }

    @MainActor
    func refreshLiveActivity() {
        #if canImport(ActivityKit) && os(iOS) && !targetEnvironment(macCatalyst)
            LiveActivityService.shared.update(conversationCount: executingSessionsPublisher.value.count, streamingSessionTextCount: streamingSessionTextCount)
        #endif
    }
}

#if DEBUG
    extension ConversationSession { static var allowedInit: Conversation.ID? }
#endif

final class ConversationSession: Identifiable {
    static let visualInputUnsupportedTitle: String.LocalizationValue = "The selected model does not support image inputs."
    static let visualInputUnsupportedMessage: String.LocalizationValue = "Switch to a model with visual capability to send images."
    static var visualInputUnsupportedHintText: String {
        joinedSentences(String(localized: visualInputUnsupportedTitle), String(localized: visualInputUnsupportedMessage))
    }
    static func joinedSentences(_ first: String, _ second: String) -> String {
        first + ((first.last.map { "。！？".contains($0) } ?? false) ? "" : " ") + second
    }
    static func requiresVisualInput(_ attachment: RichEditorView.Object.Attachment) -> Bool {
        attachment.type == .image && attachment.textRepresentation.nilIfEmpty == nil
    }
    static func hasImagesRequiringVisualInput(_ attachments: [RichEditorView.Object.Attachment], modelCapabilities: Set<ModelCapabilities>) -> Bool {
        !modelCapabilities.contains(.visual) && attachments.contains(where: requiresVisualInput)
    }

    class Models {
        var chat: ModelManager.ModelIdentifier?
        var auxiliary: ModelManager.ModelIdentifier? { chat }
    }

    /// Where loading the conversation's rows stands (Ato 6170): the list shows nothing while it loads, never a reply's
    /// "Thinking…" row, and says why when the rows are not there.
    enum LoadState: Equatable {
        /// Being opened: nothing is shown yet.
        case loading
        /// Opening takes longer than usual: the list says so, and the rows fill in when the file is open.
        case loadingSlowly
        /// The rows are shown.
        case loaded
        /// The file is still coming from iCloud: the list says so, and the rows fill in when it is here.
        case downloading
        /// The file is still in iCloud and iCloud said why it cannot download it (`ubiquitousItemDownloadingErrorKey`):
        /// the list shows the reason; the download is asked for again and the rows fill in when it is here.
        case downloadFailed(String)
        /// The file cannot be opened: the list shows the reason (`FDConvSession.unavailableText`).
        case failed(String)

        var isLoading: Bool { self == .loading || self == .loadingSlowly }
    }

    let id: Conversation.ID
    let models = Models()
    let activityText = CurrentValueSubject<String?, Never>(nil)
    let loadState = CurrentValueSubject<LoadState, Never>(.loaded)
    let toolApprovalGate = ModelToolApprovalGate()
    var mcpAuthorizationHintsShown: Set<String> = []
    var currentTask: Task<Void, Never>?
    var linkedContents: [Int: URL] = [:]
    /// Memory only: the last request sent to a cloud model in this conversation, compared with the next one to spot a prompt cache reset.
    var lastSentRequest: PromptCacheSnapshot?
    /// Main thread only: Redo (Edit) of the last user message sets it, and the next `doInfere` takes it for that turn.
    var resendsLastMessageOnNextSend = false
    /// The 6.0 conversation file engine (`FDConvSession`), or `nil` in read-only migration fallback / in-memory test sessions.
    private(set) var engine: FDConvSession?
    /// Publishes `true` when a 5.x conversation opens in read-only fallback mode (either after migration failure or
    /// inside a read-only data area with a newer format version; table 2.1 item 6, Ato 5824 M3).
    let readOnlyMigrationFallback = CurrentValueSubject<Bool, Never>(false)
    var isReadOnlyMigrationFallback: Bool { readOnlyMigrationFallback.value }

    private(set) var messages: [Message] = []
    /// `messages` for whoever reads them as what was said: without the notice that something is not in the file yet
    /// (`FDConvSession.unwrittenNoticeId`), which would pass for the newest reply.
    var conversationMessages: [Message] {
        guard let noticeId = engine?.unwrittenNoticeId else { return messages }
        return messages.filter { $0.objectId != noticeId }
    }

    /// Read off the main thread too: the message list builds its rows on a queue of its own (`MessageListView`), while
    /// the rows are replaced on the main thread. The lock keeps each read and each change whole; a change of part of it
    /// is made in place under the lock (`changeAttachments`), so two at once both stay (review of commit 8, L5).
    private(set) var attachments: [Message.ID: [Attachment]] {
        get { attachmentsLock.withLock { lockedAttachments } }
        set { attachmentsLock.withLock { lockedAttachments = newValue } }
    }

    private var lockedAttachments: [Message.ID: [Attachment]] = [:]
    private let attachmentsLock = NSLock()
    /// Message IDs already present before the current execution started, so newly flipped `isExecuting = true`
    /// never flashes completed turns' written-file cards away while the new turn's user message writes asynchronously.
    private let preExecutionMessageIDs = OSAllocatedUnfairLock<Set<Message.ID>>(initialState: [])

    func notePreExecutionMessages() {
        let ids = Set(messages.map(\.objectId))
        preExecutionMessageIDs.withLock { $0 = ids }
    }

    func clearPreExecutionMessages() {
        preExecutionMessageIDs.withLock { $0.removeAll() }
    }

    func isPreExecutionMessage(_ id: Message.ID) -> Bool {
        preExecutionMessageIDs.withLock { $0.contains(id) }
    }

    /// Changes the attachments in place, under the lock: read whole and written back, a change made meanwhile is lost.
    private func changeAttachments(_ change: (inout [Message.ID: [Attachment]]) -> Void) {
        attachmentsLock.withLock { change(&lockedAttachments) }
    }
    private var thinkingDurationTimer: [Message.ID: Timer] = [:]
    private lazy var messagesSubject: CurrentValueSubject<([Message], Bool), Never> = .init((messages, false))
    private lazy var userDidSendMessageSubject = PassthroughSubject<Message, Never>()
    var messagesDidChange: AnyPublisher<([Message], Bool), Never> { messagesSubject.eraseToAnyPublisher() }
    var userDidSendMessage: AnyPublisher<Message, Never> { userDidSendMessageSubject.eraseToAnyPublisher() }

    private var activityRoundActive = false
    private var activityLastProgressAt: Date = .distantPast
    private var activitySilenceTimer: Timer?
    private static let activitySilenceInterval: TimeInterval = 2

    var shouldAutoRename: Bool {
        get { ConversationManager.shared.conversation(identifier: id)?.shouldAutoRename ?? false }
        set { ConversationManager.shared.editConversation(identifier: id) { $0.update(\.shouldAutoRename, to: newValue) } }
    }

    init(id: Conversation.ID) {
        self.id = id
        #if DEBUG
            assert(Self.allowedInit == id)
            Self.allowedInit = nil
        #endif
        if DataAreaMigrationCoordinator.shared.isFailedConversation(id) {
            readOnlyMigrationFallback.send(true)
        } else {
            engine = FDConvSession.open(for: self)
        }
        refreshContentsFromDatabase(sanitizeInterrupted: true)
        updateModels()
    }

    /// In-memory session with no file engine, for unit tests that exercise message projection or request building directly.
    private init(inMemoryID: Conversation.ID, messages: [Message], attachments: [Message.ID: [Attachment]]) {
        id = inMemoryID
        self.messages = messages
        self.attachments = attachments
        updateModels()
    }

    static func makeInMemoryForTesting(
        id: Conversation.ID = UUID().uuidString,
        messages: [Message] = [],
        attachments: [Message.ID: [Attachment]] = [:],
    ) -> ConversationSession {
        ConversationSession(inMemoryID: id, messages: messages, attachments: attachments)
    }

    deinit {
        currentTask?.cancel()
        currentTask = nil
        thinkingDurationTimer.values.forEach { $0.invalidate() }
        let id = id
        DispatchQueue.main.async { ConversationSessionManager.shared.markSessionCompleted(id) }
    }

    private func setActivity(text: String?, roundActive: Bool? = nil, armSilence: Bool = false) {
        DispatchQueue.main.async {
            if let roundActive { self.activityRoundActive = roundActive }
            if armSilence {
                self.activityLastProgressAt = .now
                self.startActivitySilenceTimerIfNeeded()
            } else {
                self.activitySilenceTimer?.invalidate()
                self.activitySilenceTimer = nil
            }
            if self.activityText.value != text { self.activityText.send(text) }
        }
    }

    /// The 6.0 path (step 3): the conversation's package was not downloaded when this session was made; now it is, and
    /// its engine takes the place of the one that waited (`FDConvSession.waitForDownload`).
    func replaceEngine(_ opened: FDConvSession) {
        assert(Thread.isMainThread)
        engine = opened
        endActivity()
        refreshContentsFromDatabase()
    }

    /// On-demand conversion of a legacy conversation failed, so this session opens in read-only fallback mode
    /// (messages readable from `Objects.db`, export allowed, sending & DB writes disabled).
    func enterReadOnlyMigrationFallback(_ engine: FDConvSession) {
        assert(Thread.isMainThread)
        guard self.engine === engine else { return }
        self.engine = nil
        readOnlyMigrationFallback.send(true)
        endActivity()
        refreshContentsFromDatabase(sanitizeInterrupted: true)
    }

    /// Waits, without holding the main thread, until the 6.0 conversation file has finished opening.
    @MainActor
    func waitUntilOpen() async {
        while let engine, engine.isOpening, !Task.isCancelled {
            await engine.waitUntilOpen()
        }
    }

    func showActivity(_ text: String = "") { setActivity(text: text, roundActive: true) }
    func recordVisibleProgress() { setActivity(text: nil, roundActive: true, armSilence: true) }
    func hideActivity() { setActivity(text: nil) }
    func endActivity() { setActivity(text: nil, roundActive: false) }

    private func startActivitySilenceTimerIfNeeded() {
        guard activitySilenceTimer == nil else { return }
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] timer in
            guard let self else { return timer.invalidate() }
            guard activityRoundActive, Date.now.timeIntervalSince(activityLastProgressAt) >= Self.activitySilenceInterval else { return }
            activitySilenceTimer?.invalidate()
            activitySilenceTimer = nil
            if activityText.value == nil { activityText.send("") }
        }
        RunLoop.main.add(timer, forMode: .common)
        activitySilenceTimer = timer
    }

    func prepareSystemPrompt() {
        let mm = ModelManager.shared
        var prompt = mm.defaultPrompt.createPrompt()
        if let extra = mm.additionalPrompt.nilIfEmpty { prompt += "\n" + extra }
        appendNewMessage(role: .system) { $0.update(\.document, to: prompt) }
    }

    @discardableResult
    func appendNewMessage(role: Message.Role, _ block: Storage.MessageMakeInitDataBlock? = nil) -> Message {
        if let engine { return engine.appendRow(role: role, block) }
        let message = Message(deviceId: Storage.deviceId, conversationId: id)
        block?(message)
        message.update(\.role, to: role)
        if !isReadOnlyMigrationFallback {
            messages.append(message)
            if role == .user { userDidSendMessageSubject.send(message) }
        }
        return message
    }

    private func updateAttachment(_ attachment: Attachment, using object: RichEditorView.Object.Attachment) {
        attachment.update(\.objectId, to: object.id.uuidString)
        attachment.update(\.type, to: object.type.rawValue)
        attachment.update(\.name, to: object.name)
        attachment.update(\.previewImageData, to: object.previewImage)
        attachment.update(\.representedDocument, to: object.textRepresentation)
        attachment.update(\.storageSuffix, to: object.storageSuffix)
        attachment.update(\.imageRepresentation, to: object.imageRepresentation)
        attachment.conversationFile = object.conversationFile
        attachment.isTruncated = object.isTruncated
        attachment.totalLines = object.totalLines
        attachment.totalCharacters = object.totalCharacters
        attachment.originalByteCount = object.originalByteCount
    }

    func addAttachments(_ attachments: [RichEditorView.Object.Attachment], to message: Message) {
        if let engine { return engine.addAttachments(attachments, to: message) }
        if isReadOnlyMigrationFallback { return }
        let messageID = message.objectId
        let mapped = attachments.map { obj -> Attachment in
            let attachment = Attachment(deviceId: Storage.deviceId)
            attachment.update(\.messageId, to: messageID)
            updateAttachment(attachment, using: obj)
            return attachment
        }
        changeAttachments { $0[messageID, default: []].append(contentsOf: mapped) }
    }

    func updateAttachments(_ attachments: [RichEditorView.Object.Attachment], for message: Message) {
        if let engine { return engine.updateAttachments(attachments, for: message) }
        if isReadOnlyMigrationFallback { return }
        let current = self.attachments[message.objectId] ?? []
        for attachment in attachments {
            if let existing = current.first(where: { $0.objectId == attachment.id.uuidString }) { updateAttachment(existing, using: attachment) }
        }
    }

    func noteImagesRequiringVisualInput(_ attachments: [RichEditorView.Object.Attachment], modelCapabilities: Set<ModelCapabilities>) async {
        guard Self.hasImagesRequiringVisualInput(attachments, modelCapabilities: modelCapabilities) else { return }
        Logger.app.infoFile("skipping \(attachments.filter(Self.requiresVisualInput).count) image attachment(s): model does not support visual input")
        appendNewMessage(role: .hint) { $0.update(\.document, to: Self.visualInputUnsupportedHintText) }
        await requestUpdate()
    }

    func notifyMessagesDidChange(scrolling: Bool = true) {
        guard let engine else { return messagesSubject.send((messages, scrolling)) }
        // The 6.0 path changes its rows on the main thread as a reply streams; the list reads copies made there.
        FDConvSession.onMain { [self] in messagesSubject.send((engine.publishedRows(messages), scrolling)) }
    }

    /// The 6.0 path's rows (`FDConvSession`), built from the conversation file: shown as today's rows read from the
    /// database are. `sent` is a user message just added, as `appendNewMessage` announces one.
    func showRows(_ rows: [Message], attachments: [Message.ID: [Attachment]], sent: Message?) {
        messages = rows
        self.attachments = attachments
        if let sent { userDidSendMessageSubject.send(sent) }
        notifyMessagesDidChange()
    }

    func refreshContentsFromDatabase(sanitizeInterrupted: Bool = false) {
        assert(Thread.isMainThread, "refreshContentsFromDatabase must be called on main thread for UI coherence")
        if let engine { return engine.reload() }
        if loadState.value != .loaded { loadState.send(.loaded) }
        changeAttachments { $0.removeAll() }
        var loadedMessages = legacyDB.listMessages(within: id)
        if loadedMessages.isEmpty {
            let lower = id.lowercased()
            if let dbId = legacyDB.conversationList().first(where: { $0.id.lowercased() == lower })?.id, dbId != id {
                loadedMessages = legacyDB.listMessages(within: dbId)
            }
        }
        messages = loadedMessages
        linkedContents.removeAll()
        var loaded: [Message.ID: [Attachment]] = [:]
        for message in messages {
            let list = legacyDB.attachment(for: message.objectId)
            if !list.isEmpty { loaded[message.objectId] = list }
            if !message.reasoningContent.isEmpty, message.document.nilIfEmpty == nil {
                message.update(\.document, to: String(localized: "Empty message."))
            }
            if sanitizeInterrupted, message.role == .toolHint, message.toolStatus.state == 0 {
                var status = message.toolStatus
                status.state = 2
                status.message = String(localized: "Tool call was interrupted.")
                message.update(\.toolStatus, to: status)
                recordModelOutput(Self.interruptedToolCallModelText, on: message)
            }
        }
        attachments = loaded
        #if DEBUG
            assert(messages.allSatisfy { $0.conversationId.caseInsensitiveCompare(id) == .orderedSame })
        #endif
        notifyMessagesDidChange()
    }

    @inlinable func save() {
        engine?.save()
    }

    @inlinable func message(for id: Message.ID) -> Message? { messages.first { $0.objectId == id } }
    @inlinable func attachments(for messageID: Message.ID) -> [Attachment] { attachments[messageID] ?? [] }
    func versionAttachments(
        for messageID: Message.ID,
        onLoaded: (@MainActor ([String: [AttachmentsBar.Item]]) -> Void)? = nil,
    ) -> [String: [AttachmentsBar.Item]] {
        engine?.versionAttachments(for: messageID, onLoaded: onLoaded) ?? [:]
    }
    func stopThinking(for id: Message.ID) { thinkingDurationTimer.removeValue(forKey: id)?.invalidate() }
    func updateModels() { models.chat = .availableDefaultModel }

    func stopThinkingForAll() {
        thinkingDurationTimer.values.forEach { $0.invalidate() }
        thinkingDurationTimer.removeAll()
    }

    func delete(messageIdentifier: Message.ID) {
        guard let engine else { return }
        engine.afterStopping { engine.delete(messageIdentifier) }
    }

    func discard(messageIdentifier: Message.ID) {
        if let engine { return engine.discard(messageIdentifier) }
        if isReadOnlyMigrationFallback { return }
        messages.removeAll { $0.objectId == messageIdentifier }
        changeAttachments { $0[messageIdentifier] = nil }
        stopThinking(for: messageIdentifier)
    }

    func deleteCurrentAndAfter(messageIdentifier: Message.ID, completion: @escaping () -> Void = {}) {
        guard let engine else {
            completion()
            return
        }
        engine.afterStopping {
            engine.deleteCurrentAndAfter(messageIdentifier)
            completion()
        }
    }

    func update(messageIdentifier: Message.ID, content: String) {
        guard let engine else { return }
        engine.afterStopping { engine.edit(messageIdentifier, text: content) }
    }

    func update(messageIdentifier: Message.ID, reasoningContent: String) {
        guard let engine else { return }
        engine.afterStopping { engine.edit(messageIdentifier, thinking: reasoningContent) }
    }

    func startThinking(for id: Message.ID) {
        guard thinkingDurationTimer[id] == nil else { return }
        guard let message = messages.first(where: { $0.objectId == id }) else { return assertionFailure() }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            message.update(\.thinkingDuration, to: message.thinkingDuration + 1)
            notifyMessagesDidChange(scrolling: false)
        }
        RunLoop.main.add(timer, forMode: .common)
        thinkingDurationTimer[id] = timer
    }

    func nearestUserMessage(beforeOrEqual messageIdentifier: Message.ID) -> Message? {
        guard let message = self.message(for: messageIdentifier) else { return nil }
        return messages.last { !(message.creation < $0.creation) && $0.role == .user && !isAttachmentHolder($0) }
    }

    func retry(byClearAfter messageIdentifier: Message.ID) {
        guard let engine else { return }
        engine.retry(from: messageIdentifier, modelID: models.chat, object: ConversationManager.shared.getRichEditorObject(identifier: id) ?? .init())
    }
}

extension Attachment {
    var editorAttachment: RichEditorView.Object.Attachment? {
        guard let type = RichEditorView.Object.Attachment.AttachmentType(rawValue: type) else { return nil }
        return .init(
            id: UUID(uuidString: id) ?? UUID(),
            type: type,
            name: name,
            previewImage: previewImageData,
            imageRepresentation: imageRepresentation,
            textRepresentation: representedDocument,
            storageSuffix: storageSuffix,
            isTruncated: isTruncated,
            totalLines: totalLines,
            totalCharacters: totalCharacters,
            originalByteCount: originalByteCount,
            conversationFile: conversationFile,
        )
    }
}
