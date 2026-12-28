import Combine
import ConfigurableKit
import Foundation
import OrderedCollections
import os
import Storage
import UIKit

class ConversationManager: NSObject {
    static let shared = ConversationManager()
    static let removeAllEditorObjectsPublisher: PassthroughSubject<Void, Never> = .init()
    static var shouldShowGuideMessage: Bool {
        get { UserDefaults.standard.object(forKey: "ShowGuideMessage") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "ShowGuideMessage") }
    }

    static var welcomeGuideMessage: String {
        String(localized:
            """
            **Welcome to FlowDown🐦**, a blazing fast and smooth client app for LLMs with respect of your privacy.

            Use Apple Intelligence or [run local models](flowdown://settings/models/local) on supported devices. You can also [configure cloud models](flowdown://settings/models/cloud) with your own provider.

            💡 For more information, check out [our wiki](https://flowdown.ai/docs/).

            ---
            **What to do next?**

            1. Select or [add a new model](flowdown://settings/models), and **create a new conversation**.
            2. Later, you can go to [Settings](flowdown://settings) to customize your experience.
            3. For any issues, feel free to [contact us](https://discord.gg/UHKMRyJcgc).

            ✨ **Enjoy your FlowDown experience!**
            """)
    }

    @TypedStorage(key: "wiki.qaq.conversation.editor.objects", defaultValue: [:])
    private var _temporaryEditorObjects: [Conversation.ID: RichEditorView.Object] { didSet { assert(!Thread.isMainThread) } }
    var temporaryEditorObjects: [Conversation.ID: RichEditorView.Object] = [:] {
        didSet { saveObjectsSoon() }
    }
    /// Messages that left the composer and are not in the file of their conversation yet: they may wait for a switch of the
    /// data area, for that file to open, or for a reply to stop. Saved with the drafts, so they are in the composer again
    /// when the app is closed before.
    private var unwrittenMessages: [UnwrittenMessage] = [] {
        didSet { saveObjectsSoon() }
    }
    private struct UnwrittenMessage {
        let id = UUID()
        let conversation: Conversation.ID
        let object: RichEditorView.Object
        /// Was on its way while the data area was switched, which is why it may not have been sent.
        var metSwitch: Bool
        /// Is not sent any more (`putBackUnwrittenMessage`).
        var goesBack = false
    }
    let conversations: CurrentValueSubject<OrderedDictionary<Conversation.ID, Conversation>, Never> = .init([:])
    /// The conversations of a data area as their files describe them (`ConversationFileList`).
    let files = ConversationFileList()
    /// What the migration moved and the list takes over with the next look at the old database (`scanSoon`).
    let waitingChanges = OSAllocatedUnfairLock(uncheckedState: WaitingListChanges())
    /// The shortest time between two looks for missed changes of an app that stays in front.
    private static let missedChangesInterval: Duration = .seconds(60)
    /// Goes on while the device sleeps, and does not follow a clock that is set back. Tests move it.
    static var missedChangesClock: () -> ContinuousClock.Instant = { ContinuousClock.now }
    private var lastMissedChangesCheck: ContinuousClock.Instant?
    /// True at first: the system may have launched the app in the background, and nothing says that it slept there.
    private var wasInBackground = true

    override private init() {
        super.init()
        temporaryEditorObjects = Self.underLowercaseIds(_temporaryEditorObjects)
        Logger.app.infoFile("\(temporaryEditorObjects.count) temporary editor objects loaded.")
        scanAll()
        NotificationCenter.default.addObserver(
            self, selector: #selector(applicationDidBecomeActive), name: UIApplication.didBecomeActiveNotification, object: nil,
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(applicationDidEnterBackground), name: UIApplication.didEnterBackgroundNotification, object: nil,
        )
    }

    /// Nothing tells of files changed while the app was suspended. Every look goes through all conversations, and a window
    /// becomes active far more often than the app was away.
    @objc private func applicationDidBecomeActive() {
        let now = Self.missedChangesClock()
        if !wasInBackground, let last = lastMissedChangesCheck, last.duration(to: now) < Self.missedChangesInterval { return }
        // Some looks are taken in the background, too.
        if wasInBackground { AttachmentCleanup.appWasAway() }
        checkForMissedConversationChanges(wasInBackground: wasInBackground)
        wasInBackground = false
        lastMissedChangesCheck = now
    }

    @objc private func applicationDidEnterBackground() {
        wasInBackground = true
        AttachmentCleanup.appWasAway()
        // The app may be suspended before their time comes.
        showWaitingChanges()
        Task { await Self.finishFileProviderTitles() }
    }

    /// 5.x and the first 6.0 builds stored the draft of an old conversation under its id in capitals. One stored under the id in
    /// lowercase is the newer one: it stays, after what only the older one has.
    static func underLowercaseIds(_ stored: [Conversation.ID: RichEditorView.Object]) -> [Conversation.ID: RichEditorView.Object] {
        var drafts = stored
        for (id, old) in stored where id != id.lowercased() && !id.hasPrefix(ConversationIndex.placeholderIdPrefix) {
            drafts[id] = nil
            var older = old
            if let newer = stored[id.lowercased()] {
                if newer.text.contains(older.text) { older.text = "" }
                older.options = newer.options
            }
            drafts[id.lowercased()] = object(older, before: stored[id.lowercased()])
        }
        return drafts
    }

    /// Staged large-text filenames currently referenced by any draft or unwritten message.
    var referencedStagedLargeTextFiles: Set<String> {
        var names: Set<String> = []
        for draft in temporaryEditorObjects.values {
            for attachment in draft.attachments {
                if let staged = attachment.stagedFileName, !staged.isEmpty { names.insert(staged) }
            }
        }
        for pending in unwrittenMessages {
            for attachment in pending.object.attachments {
                if let staged = attachment.stagedFileName, !staged.isEmpty { names.insert(staged) }
            }
        }
        return names
    }

    /// Sweeps any orphaned staged large-text files (for example left behind after a crash) off the main thread,
    /// keeping every file referenced by restored drafts or unwritten messages and any file created after the snapshot.
    @MainActor
    @discardableResult
    func sweepOrphanedStagedLargeTextFiles(in directory: URL = LargeTextAttachmentStaging.directory) -> Task<Void, Never> {
        let referenced = referencedStagedLargeTextFiles
        let snapshotTime = Date()
        return Task.detached(priority: .utility) {
            LargeTextAttachmentStaging.sweepOrphans(keeping: referenced, createdBefore: snapshotTime, in: directory)
        }
    }

    private func cleanupUnreferencedStagedFiles(candidates: Set<String>) {
        guard !candidates.isEmpty else { return }
        let referenced = referencedStagedLargeTextFiles
        for name in candidates where !referenced.contains(name) {
            LargeTextAttachmentStaging.remove(fileName: name)
        }
    }

    private static func stagedFileNames(in object: RichEditorView.Object?) -> Set<String> {
        guard let object else { return [] }
        return Set(object.attachments.compactMap { $0.stagedFileName?.nilIfEmpty })
    }

    func getRichEditorObject(identifier: Conversation.ID) -> RichEditorView.Object? { temporaryEditorObjects[identifier] }
    func setRichEditorObject(identifier: Conversation.ID, _ object: RichEditorView.Object?) {
        let previous = Self.stagedFileNames(in: temporaryEditorObjects[identifier])
        temporaryEditorObjects[identifier] = object
        cleanupUnreferencedStagedFiles(candidates: previous)
    }
    func clearRichEditorObject() {
        let previous = referencedStagedLargeTextFiles
        temporaryEditorObjects.removeAll()
        unwrittenMessages.removeAll()
        cleanupUnreferencedStagedFiles(candidates: previous)
    }

    /// Drops what was written and not sent in these conversations.
    func forgetUnsent(in isIncluded: (Conversation.ID) -> Bool) {
        let previous = referencedStagedLargeTextFiles
        temporaryEditorObjects = temporaryEditorObjects.filter { !isIncluded($0.key) }
        unwrittenMessages.removeAll { isIncluded($0.conversation) }
        cleanupUnreferencedStagedFiles(candidates: previous)
    }

    /// Until `forgetUnwrittenMessage` is called with what this returns. On the main thread.
    func keepUntilWritten(_ object: RichEditorView.Object, to conversation: Conversation.ID) -> UUID {
        let message = UnwrittenMessage(conversation: conversation, object: object, metSwitch: DataAreaSwitchCoordinator.shared.isHoldingChats)
        unwrittenMessages.append(message)
        return message.id
    }

    /// One that goes back to the composer still does.
    func forgetUnwrittenMessage(_ id: UUID?) {
        guard let index = unwrittenMessages.firstIndex(where: { $0.id == id && !$0.goesBack }) else { return }
        let removed = unwrittenMessages.remove(at: index)
        putBackMessages(of: removed.conversation)
        let candidates = Self.stagedFileNames(in: removed.object)
        guard !candidates.isEmpty else { return }
        // Defer one main-queue turn so `FDConvSession.restoreComposer`'s async restore runs first on failed/cancelled sends.
        DispatchQueue.main.async { [weak self] in
            self?.cleanupUnreferencedStagedFiles(candidates: candidates)
        }
    }

    func dataAreaSwitchBegins() {
        for index in unwrittenMessages.indices { unwrittenMessages[index].metSwitch = true }
    }

    func metDataAreaSwitch(_ id: UUID?) -> Bool { unwrittenMessages.contains { $0.id == id && $0.metSwitch } }

    /// Puts a message that is not sent in front of what the composer of its conversation holds, unless it was written.
    /// Several go back together, in the order they were sent, once no other message to the conversation is on its way.
    func putBackUnwrittenMessage(_ id: UUID?) {
        guard let index = unwrittenMessages.firstIndex(where: { $0.id == id }) else { return }
        unwrittenMessages[index].goesBack = true
        putBackMessages(of: unwrittenMessages[index].conversation)
    }

    private func putBackMessages(of conversation: Conversation.ID) {
        let messages = unwrittenMessages.filter { $0.conversation == conversation }
        guard !messages.isEmpty, messages.allSatisfy(\.goesBack) else { return }
        unwrittenMessages.removeAll { $0.conversation == conversation }
        // A conversation that was deleted meanwhile gets nothing back.
        guard files.known(conversation) != .deleted else {
            let candidates = messages.reduce(into: Set<String>()) { $0.formUnion(Self.stagedFileNames(in: $1.object)) }
            cleanupUnreferencedStagedFiles(candidates: candidates)
            return
        }
        let draft = messages.reversed().reduce(getRichEditorObject(identifier: conversation)) { Self.object($1.object, before: $0) }
        setRichEditorObject(identifier: conversation, draft)
        NotificationCenter.default.post(name: NSNotification.Name("RefreshRichEditor"), object: conversation)
    }

    /// The drafts, each after the messages of its conversation that are not written yet.
    private var objectsToSave: [Conversation.ID: RichEditorView.Object] {
        unwrittenMessages.reversed().reduce(into: temporaryEditorObjects) { objects, message in
            objects[message.conversation] = Self.object(message.object, before: objects[message.conversation])
        }
    }

    private static func object(_ message: RichEditorView.Object, before draft: RichEditorView.Object?) -> RichEditorView.Object {
        guard let draft else { return message }
        var object = message
        // One that was put back in the composer is there already.
        let known = Set(object.attachments.map(\.id))
        object.attachments += draft.attachments.filter { !known.contains($0.id) }
        if draft.text != object.text { object.text = [object.text, draft.text].filter { !$0.isEmpty }.joined(separator: "\n\n") }
        return object
    }

    func message(within conv: Conversation.ID) -> [Message] {
        if let rows = ConversationArchive.dataAreaRows(for: conv) {
            return rows.messages
        }
        if activeDataAreaForConversations() != nil {
            guard let dbId = legacyDatabaseConversationId(for: conv) else { return [] }
            return legacyDB.listMessages(within: dbId)
        }
        return legacyMessages(within: conv)
    }

    /// Reads messages directly from the read-only legacy database (overlay fallback for unmigrated/failed legacy conversations).
    func legacyMessages(within conv: Conversation.ID) -> [Message] {
        let exact = legacyDB.listMessages(within: conv)
        if !exact.isEmpty { return exact }
        if let dbId = legacyDatabaseConversationId(for: conv), dbId != conv {
            return legacyDB.listMessages(within: dbId)
        }
        return exact
    }

    func removeAllEditorObjects() {
        clearRichEditorObject()
        Self.removeAllEditorObjectsPublisher.send(())
    }

    private func saveObjectsSoon() {
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(saveObjects), object: nil)
        perform(#selector(saveObjects), with: nil, afterDelay: 1.0)
    }

    @objc private func saveObjects() {
        let snapshot = objectsToSave
        Task.detached { [weak self] in self?.persistTemporaryEditorObjects(snapshot, message: "saved") }
    }

    @MainActor
    func saveRichEditorObjectsNow() async {
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(saveObjects), object: nil)
        let snapshot = objectsToSave
        await Task.detached { [weak self] in self?.persistTemporaryEditorObjects(snapshot, message: "flushed immediately") }.value
    }

    /// Saves the drafts as they are now, also for a process that ends right after. Runs off the main thread.
    @MainActor
    func makeRichEditorObjectsSave() -> @Sendable () -> Void {
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(saveObjects), object: nil)
        let snapshot = objectsToSave
        return { [weak self] in
            self?.persistTemporaryEditorObjects(snapshot, message: "saved before quitting")
            UserDefaults.standard.synchronize()
        }
    }

    private func persistTemporaryEditorObjects(_ snapshot: [Conversation.ID: RichEditorView.Object], message: String) {
        _temporaryEditorObjects = snapshot
        Logger.app.infoFile("\(snapshot.count) temporary editor objects \(message).")
    }

    func scanAll() {
        // Between two data areas there is no list: what is shown stays until the next one is adopted.
        guard !files.isHoldingList else { return }
        // Whatever waits is in what is read now.
        waitingChanges.withLockUnchecked { _ = $0.takeAll() }
        let items = files.merging(rows: legacyConversationRowsForOverlay())
        Logger.database.infoFile("scanned \(items.count) conversations")
        conversations.send(OrderedDictionary(uniqueKeysWithValues: items.map { ($0.id, $0) }))
        // From the end of it: on a slow device, too, most of the time is for the person.
        waitingChanges.withLockUnchecked { $0.listedAt = .now() }
    }

    func initialConversation() -> Conversation {
        if let firstItem = usableConversations.first {
            let isEmpty: Bool
            if Thread.isMainThread,
               let cached = ConversationSessionManager.shared.cachedSession(for: firstItem.id),
               let engine = cached.engine,
               !engine.isOpening,
               engine.openError == nil,
               !engine.isWaitingForDownload
            {
                isEmpty = cached.messages.isEmpty
            } else if let indexed = files.entry(for: firstItem.id) {
                isEmpty = indexed.isDownloaded && indexed.hasChatMessages == false && indexed.rowCount == 0
            } else if activeDataAreaForConversations() != nil {
                isEmpty = legacyDatabaseConversationId(for: firstItem.id).map { legacyDB.listMessages(within: $0).isEmpty } ?? false
            } else {
                isEmpty = legacyMessages(within: firstItem.id).isEmpty
            }
            if isEmpty {
                Logger.database.debugFile("using first empty conversation id: \(firstItem.id)")
                return firstItem
            }
        }
        Logger.database.infoFile("creating a new conversation")
        return createNewConversation()
    }

    func createNewConversation(_ block: Storage.ConversationMakeInitDataBlock? = nil, autoSelect: Bool = false) -> Conversation {
        let object: Conversation
        if let root = dataAreaConversationsRoot() {
            object = makeConversationInDataArea(root: root, block)
        } else if isOpeningDataArea {
            // The launch is opening the data area: its rules, without the main thread waiting.
            object = makeConversationInDataArea(root: nil, block)
        } else {
            // Data area unavailable: return a non-persisted placeholder without mutating any legacy database.
            let now = ConversationTimestamp.milliseconds(of: Date())
            let creation = Date(timeIntervalSince1970: TimeInterval(now) / 1000)
            let placeholder = Conversation.inMemory(id: FDConvStore.newId(), creation: creation)
            placeholder.update(\.title, to: String(localized: "Conversation"))
            if placeholder.modelId?.isEmpty ?? true {
                placeholder.update(\.modelId, to: ModelManager.ModelIdentifier.defaultModelForConversation)
            }
            block?(placeholder)
            Logger.database.errorFile("[KWWK] data area unavailable; returning non-persisted placeholder conversation \(placeholder.id)")
            return placeholder
        }
        Logger.database.infoFile("created new conversation id: \(object.id)")
        let session = ConversationSessionManager.shared.session(for: object.id)

        if ConversationManager.shouldShowGuideMessage, conversations.value.count <= 1 {
            let guide = Self.welcomeGuideMessage
            session.appendNewMessage(role: .assistant) { $0.update(\.document, to: guide) }
            session.save()
            session.notifyMessagesDidChange()
            editConversation(identifier: object.id) {
                $0.update(\.title, to: String(localized: "Introduction to FlowDown"))
                $0.update(\.icon, to: ConversationIcon.data(emoji: "🥳"))
                $0.update(\.shouldAutoRename, to: false)
            }
            ConversationManager.shouldShowGuideMessage = false
        }

        session.prepareSystemPrompt()
        if autoSelect { ChatSelection.shared.select(object.id, options: [.collapseSidebar, .focusEditor]) }
        return object
    }

    func conversation(identifier: Conversation.ID?) -> Conversation? {
        guard let identifier else { return nil }
        if files.known(identifier) == .deleted { return nil }
        if let cached = conversations.value[identifier] ?? conversations.value[identifier.lowercased()] { return cached }
        if let indexed = files.conversation(for: identifier) { return indexed }
        return legacyConversationOverlayRow(identifier: identifier)
    }

    /// `isAutomatic`: the app makes it up itself, and what was chosen on any device stays (`FDConvStore.describe(automatic:)`).
    func editConversation(identifier: Conversation.ID, isAutomatic: Bool = false, block: @escaping (inout Conversation) -> Void) {
        if isMovingConversationFiles {
            let later = { [self] in editConversation(identifier: identifier, isAutomatic: isAutomatic, block: block) }
            return isAutomatic ? whenConversationFilesMoved(later) : editWhileFilesAreMoved(identifier: identifier, by: block, later: later)
        }
        // A dialog may have been opened on the temporary id of a conversation that arrived since.
        let identifier = files.arrivedConversationId(for: identifier) ?? identifier
        if let root = dataAreaConversationsRoot() { return editConversationInDataArea(identifier: identifier, root: root, isAutomatic: isAutomatic, block: block) }
        if isOpeningDataArea { return editConversationInDataArea(identifier: identifier, root: nil, isAutomatic: isAutomatic, block: block) }
        Logger.database.errorFile("[KWWK] data area unavailable; refusing conversation edit for \(SyncLog.id(identifier))")
    }

    /// Keeps `modelId` in the conversation's file as the model chosen for it. A conversation without one follows the default
    /// model.
    func chooseModel(_ modelId: ModelManager.ModelIdentifier, for identifier: Conversation.ID) {
        if isMovingConversationFiles, !modelId.isEmpty {
            return editWhileFilesAreMoved(identifier: identifier, chosenModelId: modelId, by: { _ in }, later: { [self] in chooseModel(modelId, for: identifier) })
        }
        let root = dataAreaConversationsRoot()
        guard !modelId.isEmpty, root != nil || isOpeningDataArea else { return }
        editConversationInDataArea(identifier: identifier, root: root, chosenModelId: modelId) { _ in }
    }

    func duplicateConversation(identifier: Conversation.ID) -> Conversation.ID? {
        switch duplicateConversationFile(identifier: identifier) {
        case let .copied(copy): return copy
        case .failed: return nil
        }
    }

    func deleteConversation(identifier: Conversation.ID) {
        deleteConversationAndFile(identifier: identifier)
    }

    @MainActor
    func endAllRepliesBeforeErase(timeout: Duration = .seconds(10)) async -> [Conversation.ID] {
        let erasedIdentifiers = Array(conversations.value.keys)
        let sessions = erasedIdentifiers.compactMap { ConversationSessionManager.shared.cachedSession(for: $0) }
        for session in sessions { session.cancelCurrentTask {} }
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while sessions.contains(where: { $0.currentTask != nil }), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(100)) }
        return erasedIdentifiers
    }

    @MainActor
    func didEraseAllData(erasedConversations: [Conversation.ID]) {
        ConversationManager.shouldShowGuideMessage = true
        scanAll()
        for identifier in erasedConversations {
            ConversationSessionManager.shared.cachedSession(for: identifier)?.engine?.close()
            ConversationSessionManager.shared.invalidateSession(for: identifier)
        }
    }

    func recentConversations() -> [ConversationSearchResult] {
        Self.buildRecentResults(
            conversations: usableConversations,
            previewProvider: { id in
                self.recentMessagePreview(for: id)
            },
        )
    }

    private func recentMessagePreview(for id: Conversation.ID) -> String? {
        if Thread.isMainThread,
           let cached = ConversationSessionManager.shared.cachedSession(for: id),
           let engine = cached.engine,
           !engine.isOpening,
           engine.openError == nil,
           !engine.isWaitingForDownload
        {
            return Self.latestNonSystemMessagePreview(in: cached.conversationMessages)
        }
        if !Thread.isMainThread,
           files.known(id) == .described,
           files.entry(for: id)?.isDownloaded != false
        {
            let lower = id.lowercased()
            let needsFreshFileRead = ConversationSessionManager.shared.cachedConversationFileIDsSnapshot().contains(lower)
                || files.entry(for: id)?.isIndexed == false
            if needsFreshFileRead, let rows = ConversationArchive.dataAreaRows(for: id) {
                return Self.latestNonSystemMessagePreview(in: rows.messages)
            }
        }
        let indexed = files.lastMessagePreview(for: id)
        if indexed.found { return indexed.preview }
        if activeDataAreaForConversations() != nil {
            guard let dbId = legacyDatabaseConversationId(for: id) else { return nil }
            return Self.latestNonSystemMessagePreview(in: legacyDB.listMessages(within: dbId))
        }
        return Self.latestNonSystemMessagePreview(in: legacyMessages(within: id))
    }

    func searchConversations(query: String) -> [ConversationSearchResult] {
        searchConversationsOnDataAreaPath(query: query)
    }

    private func searchConversationsOnDataAreaPath(query: String) -> [ConversationSearchResult] {
        guard let trimmedQuery = query.nilIfEmpty else { return [] }
        let snapshot = snapshotActiveConversations(renderEmojiIcon: Thread.isMainThread)
        let sorted = Self.sortedConversationsByRecency(snapshot)

        var latestIndexMatchByConversation: [String: ConversationIndex.FullTextMessageMatch] = [:]
        if let index = files.activeIndex, let matches = try? index.searchMessages(matching: trimmedQuery) {
            for match in matches {
                let key = match.conversationId.lowercased()
                if latestIndexMatchByConversation[key] == nil {
                    latestIndexMatchByConversation[key] = match
                }
            }
        }
        let openFileIDs = ConversationSessionManager.shared.cachedConversationFileIDsSnapshot()
        let hasActiveDataArea = activeDataAreaForConversations() != nil

        var titleResults: [ConversationSearchResult] = []
        var messageResults: [ConversationSearchResult] = []
        for conversation in sorted {
            let id = conversation.id
            let lower = id.lowercased()
            if conversation.title.range(of: trimmedQuery, options: [.caseInsensitive]) != nil {
                titleResults.append(ConversationSearchResult(
                    conversation: conversation,
                    matchType: .title,
                    matchedText: conversation.title,
                    messagePreview: recentMessagePreview(for: id),
                ))
                continue
            }

            if let matchedText = matchingMessageTextOnDataAreaPath(
                conversationId: id,
                lowerId: lower,
                query: trimmedQuery,
                openFileIDs: openFileIDs,
                latestIndexMatchByConversation: latestIndexMatchByConversation,
                hasActiveDataArea: hasActiveDataArea,
            ) {
                messageResults.append(ConversationSearchResult(
                    conversation: conversation,
                    matchType: .message,
                    matchedText: trimmedQuery,
                    messagePreview: Self.extractPreview(from: matchedText, around: trimmedQuery),
                ))
            }
        }
        return titleResults + messageResults
    }

    private func matchingMessageTextOnDataAreaPath(
        conversationId id: Conversation.ID,
        lowerId lower: String,
        query trimmedQuery: String,
        openFileIDs: Set<String>,
        latestIndexMatchByConversation: [String: ConversationIndex.FullTextMessageMatch],
        hasActiveDataArea: Bool,
    ) -> String? {
        if Thread.isMainThread,
           let cached = ConversationSessionManager.shared.cachedSession(for: id),
           let engine = cached.engine,
           !engine.isOpening,
           engine.openError == nil,
           !engine.isWaitingForDownload
        {
            return Self.latestMatchingMessageText(in: cached.conversationMessages, query: trimmedQuery)
        }

        switch files.known(id) {
        case .deleted:
            return nil
        case .described:
            let entry = files.entry(for: id)
            guard entry?.isDownloaded != false else { return nil }
            let needsFreshFileRead = openFileIDs.contains(lower) || files.activeIndex == nil || entry?.isIndexed == false
            if needsFreshFileRead, !Thread.isMainThread, let rows = ConversationArchive.dataAreaRows(for: id) {
                return Self.latestMatchingMessageText(in: rows.messages, query: trimmedQuery)
            }
            return latestIndexMatchByConversation[lower]?.content
        case .unknown:
            if hasActiveDataArea {
                guard let dbId = legacyDatabaseConversationId(for: id) else { return nil }
                return Self.latestMatchingMessageText(in: legacyDB.listMessages(within: dbId), query: trimmedQuery)
            }
            if !Thread.isMainThread, let rows = ConversationArchive.dataAreaRows(for: id) {
                return Self.latestMatchingMessageText(in: rows.messages, query: trimmedQuery)
            }
            return Self.latestMatchingMessageText(in: legacyMessages(within: id), query: trimmedQuery)
        }
    }

    private static func latestMatchingMessageText(in messages: [Message], query trimmedQuery: String) -> String? {
        if let docMatch = messages.last(where: { $0.role != .system && $0.role != .compaction && $0.document.range(of: trimmedQuery, options: [.caseInsensitive]) != nil }) {
            return docMatch.document
        }
        if let reasoningMatch = messages.last(where: { $0.role == .assistant && $0.reasoningContent.range(of: trimmedQuery, options: [.caseInsensitive]) != nil }) {
            return reasoningMatch.reasoningContent
        }
        return nil
    }

    static func buildRecentResults(conversations: [Conversation], messagesProvider: (Conversation.ID) -> [Message]) -> [ConversationSearchResult] {
        buildRecentResults(conversations: conversations, previewProvider: { latestNonSystemMessagePreview(in: messagesProvider($0)) })
    }

    static func buildRecentResults(conversations: [Conversation], previewProvider: (Conversation.ID) -> String?) -> [ConversationSearchResult] {
        sortedRecentConversations(conversations).map {
            ConversationSearchResult(conversation: $0, matchType: .recent, matchedText: "", messagePreview: previewProvider($0.id))
        }
    }

    static func buildSearchResults(query: String, conversations: [Conversation], messagesProvider: (Conversation.ID) -> [Message]) -> [ConversationSearchResult] {
        guard let trimmedQuery = query.nilIfEmpty else { return [] }
        var titleResults: [ConversationSearchResult] = []
        var messageResults: [ConversationSearchResult] = []
        for conversation in sortedConversationsByRecency(conversations) {
            let messages = messagesProvider(conversation.id)
            if conversation.title.range(of: trimmedQuery, options: [.caseInsensitive]) != nil {
                titleResults.append(ConversationSearchResult(conversation: conversation, matchType: .title, matchedText: conversation.title, messagePreview: latestNonSystemMessagePreview(in: messages)))
            } else if let match = messages.last(where: { $0.role != .system && $0.role != .compaction && $0.document.range(of: trimmedQuery, options: [.caseInsensitive]) != nil }) {
                messageResults.append(ConversationSearchResult(conversation: conversation, matchType: .message, matchedText: trimmedQuery, messagePreview: extractPreview(from: match.document, around: trimmedQuery)))
            }
        }
        return titleResults + messageResults
    }

    static func sortedRecentConversations(_ conversations: [Conversation]) -> [Conversation] {
        conversations.sorted { $0.isFavorite != $1.isFavorite ? $0.isFavorite : isMoreRecent($0, $1) }
    }
    static func sortedConversationsByRecency(_ conversations: [Conversation]) -> [Conversation] { conversations.sorted(by: isMoreRecent) }
    private static func isMoreRecent(_ lhs: Conversation, _ rhs: Conversation) -> Bool { lhs.creation != rhs.creation ? lhs.creation > rhs.creation : lhs.id < rhs.id }

    static func latestNonSystemMessagePreview(in messages: [Message], maxLength: Int = 140) -> String? {
        for message in messages.reversed() where message.role != .system && message.role != .compaction && !message.role.isSupplementKind && message.role != .toolHint {
            if let collapsed = collapsedSingleLinePreview(from: message.document, maxLength: maxLength) { return collapsed }
        }
        return nil
    }

    static func collapsedSingleLinePreview(from text: String, maxLength: Int = 140) -> String? {
        let collapsed = text.collapsedWhitespace
        guard !collapsed.isEmpty else { return nil }
        return collapsed.count <= maxLength ? collapsed : String(collapsed.prefix(maxLength))
    }

    static func extractPreview(from text: String, around query: String, maxLength: Int = 100) -> String {
        let normalized = text.collapsedWhitespace
        let source: String
        let matchRange: Range<String.Index>
        if let range = normalized.range(of: query, options: [.caseInsensitive]) { (source, matchRange) = (normalized, range) }
        else if let range = text.range(of: query, options: [.caseInsensitive]) { (source, matchRange) = (text, range) }
        else { return String(normalized.prefix(maxLength)) }
        let startIndex = source.index(matchRange.lowerBound, offsetBy: -min(30, source.distance(from: source.startIndex, to: matchRange.lowerBound)))
        let endIndex = source.index(matchRange.upperBound, offsetBy: min(70, source.distance(from: matchRange.upperBound, to: source.endIndex)))
        var preview = String(source[startIndex ..< endIndex]).collapsedWhitespace
        if startIndex > source.startIndex { preview = "..." + preview }
        if endIndex < source.endIndex { preview += "..." }
        return preview.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

extension Conversation {
    var interfaceImage: UIImage { UIImage(data: icon) ?? "💬".textToImage(size: 64) ?? .init(systemName: "quote.bubble") ?? .starShine }
}
