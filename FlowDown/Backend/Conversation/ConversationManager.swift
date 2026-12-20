import Combine
import ConfigurableKit
import Foundation
import OrderedCollections
import Storage
import UIKit

class ConversationManager: NSObject {
    static let shared = ConversationManager()
    static let removeAllEditorObjectsPublisher: PassthroughSubject<Void, Never> = .init()
    static var shouldShowGuideMessage: Bool {
        get { UserDefaults.standard.object(forKey: "ShowGuideMessage") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "ShowGuideMessage") }
    }

    @TypedStorage(key: "wiki.qaq.conversation.editor.objects", defaultValue: [:])
    private var _temporaryEditorObjects: [Conversation.ID: RichEditorView.Object] { didSet { assert(!Thread.isMainThread) } }
    var temporaryEditorObjects: [Conversation.ID: RichEditorView.Object] = [:] {
        didSet {
            NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(saveObjects), object: nil)
            perform(#selector(saveObjects), with: nil, afterDelay: 1.0)
        }
    }
    let conversations: CurrentValueSubject<OrderedDictionary<Conversation.ID, Conversation>, Never> = .init([:])
    /// The conversations of a data area as their files describe them (step 3, switch on; `ConversationFileList`).
    let files = ConversationFileList()
    private var cancellables = Set<AnyCancellable>()

    override private init() {
        super.init()
        temporaryEditorObjects = _temporaryEditorObjects
        Logger.app.infoFile("\(temporaryEditorObjects.count) temporary editor objects loaded.")
        scanAll()
        Publishers.Merge(
            NotificationCenter.default.publisher(for: SyncEngine.ConversationChanged),
            NotificationCenter.default.publisher(for: SyncEngine.LocalDataDeleted),
        )
        .debounce(for: .seconds(2), scheduler: RunLoop.main)
        .sink { [weak self] _ in
            guard !ConversationSessionManager.usesConversationFile() else { return }
            self?.scanAll()
        }
        .store(in: &cancellables)
    }

    func getRichEditorObject(identifier: Conversation.ID) -> RichEditorView.Object? { temporaryEditorObjects[identifier] }
    func setRichEditorObject(identifier: Conversation.ID, _ object: RichEditorView.Object?) { temporaryEditorObjects[identifier] = object }
    func clearRichEditorObject() { temporaryEditorObjects.removeAll() }
    func message(within conv: Conversation.ID) -> [Message] {
        if ConversationSessionManager.usesConversationFile() {
            if let rows = ConversationArchive.dataAreaRows(for: conv) {
                return rows.messages
            }
            if activeDataAreaForConversations() != nil {
                guard let dbId = legacyDatabaseConversationId(for: conv) else { return [] }
                return legacyDB.listMessages(within: dbId)
            }
        }
        return legacyMessages(within: conv)
    }

    /// Reads messages directly from the legacy database (5.x path, or read-only overlay fallback for unmigrated/failed legacy conversations).
    func legacyMessages(within conv: Conversation.ID) -> [Message] {
        let usesFile = ConversationSessionManager.usesConversationFile()
        let reader: any LegacyDatabaseReading = usesFile ? legacyDB : sdb
        let exact = reader.listMessages(within: conv)
        if !exact.isEmpty || !usesFile { return exact }
        if let dbId = legacyDatabaseConversationId(for: conv), dbId != conv {
            return reader.listMessages(within: dbId)
        }
        return exact
    }

    func removeAllEditorObjects() {
        clearRichEditorObject()
        Self.removeAllEditorObjectsPublisher.send(())
    }

    @objc private func saveObjects() {
        let snapshot = temporaryEditorObjects
        Task.detached { [weak self] in self?.persistTemporaryEditorObjects(snapshot, message: "saved") }
    }

    @MainActor
    func saveRichEditorObjectsNow() async {
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(saveObjects), object: nil)
        let snapshot = temporaryEditorObjects
        await Task.detached { [weak self] in self?.persistTemporaryEditorObjects(snapshot, message: "flushed immediately") }.value
    }

    private func persistTemporaryEditorObjects(_ snapshot: [Conversation.ID: RichEditorView.Object], message: String) {
        _temporaryEditorObjects = snapshot
        Logger.app.infoFile("\(snapshot.count) temporary editor objects \(message).")
    }

    func scanAll() {
        let items = files.merging(rows: legacyConversationRowsForOverlay())
        Logger.database.infoFile("scanned \(items.count) conversations")
        conversations.send(OrderedDictionary(uniqueKeysWithValues: items.map { ($0.id, $0) }))
    }

    func initialConversation() -> Conversation {
        if let firstItem = conversations.value.values.first {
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
            } else if ConversationSessionManager.usesConversationFile(), activeDataAreaForConversations() != nil {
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
            // The launch is opening the data area (step 3, commit 3.5): its rules, without the main thread waiting.
            object = makeConversationInDataArea(root: nil, block)
        } else if isDataAreaUnavailableOrReadOnlyDB {
            // Step 3, commit 8.1 (Ato 5846 H1): NEVER fall back to writable `sdb.conversationMake` (which would
            // silently fail on read-only DB and hit `preconditionFailure()`). Return a non-persisted placeholder.
            let now = ConversationTimestamp.milliseconds(of: Date())
            let creation = Date(timeIntervalSince1970: TimeInterval(now) / 1000)
            let placeholder = Conversation.inMemory(id: FDConvStore.newId(), creation: creation)
            placeholder.update(\.title, to: String(localized: "Conversation"))
            if placeholder.modelId?.isEmpty ?? true {
                placeholder.update(\.modelId, to: ModelManager.ModelIdentifier.defaultModelForConversation)
            }
            block?(placeholder)
            Logger.database.errorFile("[KWWK] data area unavailable or legacy DB read-only; returning non-persisted placeholder conversation \(placeholder.id)")
            return placeholder
        } else {
            let tempObject = sdb.conversationMake {
                $0.update(\.title, to: String(localized: "Conversation"))
                if $0.modelId?.isEmpty ?? true { $0.update(\.modelId, to: ModelManager.ModelIdentifier.defaultModelForConversation) }
                block?($0)
            }
            scanAll()
            guard let found = sdb.conversationWith(identifier: tempObject.id) else { preconditionFailure() }
            object = found
        }
        Logger.database.infoFile("created new conversation id: \(object.id)")
        let session = ConversationSessionManager.shared.session(for: object.id)

        if ConversationManager.shouldShowGuideMessage, conversations.value.count <= 1 {
            let guide = String(localized:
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

    func editConversation(identifier: Conversation.ID, block: @escaping (inout Conversation) -> Void) {
        if let root = dataAreaConversationsRoot() { return editConversationInDataArea(identifier: identifier, root: root, block: block) }
        if isOpeningDataArea { return editConversationInDataArea(identifier: identifier, root: nil, block: block) }
        if isDataAreaUnavailableOrReadOnlyDB {
            Logger.database.errorFile("[KWWK] data area unavailable or legacy DB read-only; refusing conversation edit for \(identifier)")
            return
        }
        guard var conv = conversation(identifier: identifier) else { return }
        block(&conv)
        sdb.conversationUpdate(object: conv)
        scanAll()
    }

    func duplicateConversation(identifier: Conversation.ID) -> Conversation.ID? {
        switch duplicateConversationFile(identifier: identifier) {
        case let .copied(copy): return copy
        case .failed: return nil
        case .noFile: break
        }
        if isDataAreaUnavailableOrReadOnlyDB {
            Logger.database.errorFile("[KWWK] data area unavailable or legacy DB read-only; refusing conversation duplicate for \(identifier)")
            return nil
        }
        let ans = sdb.conversationDuplicate(identifier: identifier) { $0.update(\.title, to: String(localized: "\($0.title) Copy")) }
        scanAll()
        return ans
    }

    func deleteConversation(identifier: Conversation.ID) {
        if usesConversationFile(identifier) { return deleteConversationAndFile(identifier: identifier) }
        ConversationSessionManager.shared.session(for: identifier).cancelCurrentTask {}
        sdb.conversationRemove(conversationWith: identifier)
        try? Storage.db().deleteSummary(forConversation: identifier.description)
        setRichEditorObject(identifier: identifier, nil)
        scanAll()
        ConversationSessionManager.shared.invalidateSession(for: identifier)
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
        clearRichEditorObject()
        ConversationManager.shouldShowGuideMessage = true
        scanAll()
        for identifier in erasedConversations {
            ConversationSessionManager.shared.cachedSession(for: identifier)?.engine?.close()
            ConversationSessionManager.shared.invalidateSession(for: identifier)
        }
    }

    func recentConversations() -> [ConversationSearchResult] {
        Self.buildRecentResults(
            conversations: Array(conversations.value.values),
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
            return Self.latestNonSystemMessagePreview(in: cached.messages)
        }
        if !Thread.isMainThread,
           ConversationSessionManager.usesConversationFile(),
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
        if ConversationSessionManager.usesConversationFile(), activeDataAreaForConversations() != nil {
            guard let dbId = legacyDatabaseConversationId(for: id) else { return nil }
            return Self.latestNonSystemMessagePreview(in: legacyDB.listMessages(within: dbId))
        }
        return Self.latestNonSystemMessagePreview(in: legacyMessages(within: id))
    }

    func searchConversations(query: String) -> [ConversationSearchResult] {
        guard ConversationSessionManager.usesConversationFile() else {
            return Self.buildSearchResults(query: query, conversations: Array(conversations.value.values)) { self.legacyMessages(within: $0) }
        }
        return searchConversationsOnDataAreaPath(query: query)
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
            return Self.latestMatchingMessageText(in: cached.messages, query: trimmedQuery)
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
        if let docMatch = messages.last(where: { $0.role != .system && $0.document.range(of: trimmedQuery, options: [.caseInsensitive]) != nil }) {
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
            } else if let match = messages.last(where: { $0.role != .system && $0.document.range(of: trimmedQuery, options: [.caseInsensitive]) != nil }) {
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
        for message in messages.reversed() where message.role != .system && !message.role.isSupplementKind && message.role != .toolHint {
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
