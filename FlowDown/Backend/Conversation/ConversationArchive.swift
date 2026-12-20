import Foundation
import Storage

/// Text of one saved chat message, whether loaded as a full `Message` row or as a lightweight text record.
protocol ConversationTextEntry {
    var id: String { get }
    var role: Message.Role { get }
    var creation: Date { get }
    var document: String { get }
    var reasoningContent: String { get }
}

extension Message: ConversationTextEntry {}
extension MessageTextRecord: ConversationTextEntry {}

/// Read-only access to saved conversation text, shared by the Shortcuts actions and the conversation model tools.
/// Storage only returns rows that are not removed, so deleted conversations and messages never show up here.
enum ConversationArchive {
    static let chatRoles: Set<Message.Role> = [.user, .assistant]

    /// Failed replies, and assistant turns with nothing to show such as turns that only called tools.
    static let hiddenReplies = HiddenReplyFilter(failurePrefix: ReplyErrorDocument.prefix, placeholders: MessageListView.emptyReplyPlaceholders)

    static func chatMessages(in conversationID: Conversation.ID) -> [Message] {
        if ConversationSessionManager.usesConversationFile() {
            if let rows = dataAreaRows(for: conversationID) {
                return rows.messages.filter { chatRoles.contains($0.role) }
            }
            guard let dbId = ConversationManager.shared.legacyDatabaseConversationId(for: conversationID) else { return [] }
            return legacyDB.listMessages(within: dbId).filter { chatRoles.contains($0.role) }
        }
        return sdb.listMessages(within: conversationID).filter { chatRoles.contains($0.role) }
    }

    /// With `hidesEmptyAndFailedReplies` the `hiddenReplies` are left out and placeholder replies read as empty, so only what a person sees remains.
    /// Off by default, which keeps every chat message.
    static func chatMessageTexts(in conversationID: Conversation.ID, includesReasoning: Bool = true, hidesEmptyAndFailedReplies: Bool = false) -> [MessageTextRecord] {
        if ConversationSessionManager.usesConversationFile() {
            if let rows = dataAreaRows(for: conversationID) {
                return messageTextRecords(
                    from: rows,
                    conversationID: conversationID,
                    includesReasoning: includesReasoning,
                    hidesEmptyAndFailedReplies: hidesEmptyAndFailedReplies,
                )
            }
            guard let dbId = ConversationManager.shared.legacyDatabaseConversationId(for: conversationID) else { return [] }
            return legacyDB.listMessageTexts(
                within: dbId, roles: chatRoles, includesReasoning: includesReasoning,
                hiding: hidesEmptyAndFailedReplies ? hiddenReplies : nil,
            )
        }
        return sdb.listMessageTexts(
            within: conversationID, roles: chatRoles, includesReasoning: includesReasoning,
            hiding: hidesEmptyAndFailedReplies ? hiddenReplies : nil,
        )
    }

    /// Reads chat message texts and their attachment file names together in one pass (avoids double-reading `.fdconv`).
    static func chatMessageTextsAndAttachmentNames(
        in conversationID: Conversation.ID,
        includesReasoning: Bool = true,
        hidesEmptyAndFailedReplies: Bool = false,
    ) -> (messages: [MessageTextRecord], attachmentNames: [Message.ID: [String]]) {
        if ConversationSessionManager.usesConversationFile() {
            if let rows = dataAreaRows(for: conversationID) {
                let messages = messageTextRecords(
                    from: rows,
                    conversationID: conversationID,
                    includesReasoning: includesReasoning,
                    hidesEmptyAndFailedReplies: hidesEmptyAndFailedReplies,
                )
                let names = extractAttachmentNames(from: rows, forMessages: messages.map(\.id))
                return (messages, names)
            }
            guard let dbId = ConversationManager.shared.legacyDatabaseConversationId(for: conversationID) else {
                return ([], [:])
            }
            let messages = legacyDB.listMessageTexts(
                within: dbId, roles: chatRoles, includesReasoning: includesReasoning,
                hiding: hidesEmptyAndFailedReplies ? hiddenReplies : nil,
            )
            return (messages, legacyDB.attachmentNames(forMessages: messages.map(\.id)))
        }
        let messages = sdb.listMessageTexts(
            within: conversationID, roles: chatRoles, includesReasoning: includesReasoning,
            hiding: hidesEmptyAndFailedReplies ? hiddenReplies : nil,
        )
        return (messages, sdb.attachmentNames(forMessages: messages.map(\.id)))
    }

    /// Attachment display names (falling back to attachment type when unnamed) for `messageIDs` in `conversationID`.
    static func attachmentNames(in conversationID: Conversation.ID, forMessages messageIDs: [Message.ID]) -> [Message.ID: [String]] {
        guard !messageIDs.isEmpty else { return [:] }
        if ConversationSessionManager.usesConversationFile() {
            if let rows = dataAreaRows(for: conversationID) {
                return extractAttachmentNames(from: rows, forMessages: messageIDs)
            }
            guard ConversationManager.shared.legacyDatabaseConversationId(for: conversationID) != nil else { return [:] }
            return legacyDB.attachmentNames(forMessages: messageIDs)
        }
        return sdb.attachmentNames(forMessages: messageIDs)
    }

    /// Chat message count and latest message time per conversation; `hidesEmptyAndFailedReplies` counts what `chatMessageTexts` returns without reasoning.
    static func chatMessageActivity(hidesEmptyAndFailedReplies: Bool = false) -> [Conversation.ID: ConversationMessageActivity] {
        guard ConversationSessionManager.usesConversationFile() else {
            return sdb.messageActivity(roles: chatRoles, hiding: hidesEmptyAndFailedReplies ? hiddenReplies : nil)
        }
        let manager = ConversationManager.shared
        let described = manager.files.allDescribedEntries()
        let openFileIDs = ConversationSessionManager.shared.cachedConversationFileIDsSnapshot()
        var result: [Conversation.ID: ConversationMessageActivity] = [:]
        var coveredLowerIds: Set<String> = []

        for entry in described {
            let lower = entry.id.lowercased()
            coveredLowerIds.insert(lower)
            guard entry.isDownloaded else { continue }
            let needsFreshRead = openFileIDs.contains(lower) || !entry.isIndexed
            if needsFreshRead {
                let texts = chatMessageTexts(in: entry.id, includesReasoning: false, hidesEmptyAndFailedReplies: hidesEmptyAndFailedReplies)
                if let latest = texts.map(\.creation).max(), !texts.isEmpty {
                    result[entry.id] = ConversationMessageActivity(messageCount: texts.count, latestMessage: latest)
                }
            } else {
                let count = hidesEmptyAndFailedReplies ? entry.visibleChatMessageCount : entry.chatMessageCount
                let latest = hidesEmptyAndFailedReplies ? entry.latestVisibleChatMessage : entry.latestChatMessage
                if count > 0, let latest {
                    result[entry.id] = ConversationMessageActivity(messageCount: count, latestMessage: latest)
                }
            }
        }

        let overlayRows = manager.legacyConversationRowsForOverlay().filter {
            let lower = $0.id.lowercased()
            return !coveredLowerIds.contains(lower) && manager.files.known($0.id) != .deleted
        }
        if !overlayRows.isEmpty {
            let legacyActivity = legacyDB.messageActivity(roles: chatRoles, hiding: hidesEmptyAndFailedReplies ? hiddenReplies : nil)
            let legacyByLower = Dictionary(uniqueKeysWithValues: legacyActivity.map { ($0.key.lowercased(), $0.value) })
            for row in overlayRows {
                if let activity = legacyActivity[row.id] ?? legacyByLower[row.id.lowercased()] {
                    result[row.id] = activity
                }
            }
        }
        return result
    }

    /// Reads display rows and attachment metadata for a 6.0 `.fdconv` conversation without loading attachment binary files.
    /// Returns `nil` when 6.0 path is off or `conversationID` has no `.fdconv` representation (allowing legacy overlay fallback).
    static func dataAreaRows(for conversationID: Conversation.ID) -> FDConvDisplayRows.Rows? {
        guard ConversationSessionManager.usesConversationFile() else { return nil }
        let manager = ConversationManager.shared
        let known = manager.files.known(conversationID)
        if known == .deleted { return FDConvDisplayRows.Rows() }

        if Thread.isMainThread,
           let cached = ConversationSessionManager.shared.cachedSession(for: conversationID),
           let engine = cached.engine,
           !engine.isOpening,
           engine.openError == nil,
           !engine.isWaitingForDownload
        {
            var attachmentsByMessage: [String: [Attachment]] = [:]
            for message in cached.messages {
                let list = cached.attachments(for: message.objectId)
                if !list.isEmpty { attachmentsByMessage[message.objectId] = list }
            }
            return FDConvDisplayRows.Rows(messages: cached.messages, attachments: attachmentsByMessage)
        }

        let entry = manager.files.entry(for: conversationID)
        if let entry, !entry.isDownloaded {
            return FDConvDisplayRows.Rows()
        }

        let root: URL? = manager.dataAreaConversationsRoot()
            ?? (Thread.isMainThread ? FDConvSession.packageRootWithoutWaiting() : try? FDConvSession.packageRoot())
        guard let root else {
            return known == .described ? FDConvDisplayRows.Rows() : nil
        }

        let resolvedPackageURL: URL?
        if let relPath = entry?.packagePath ?? manager.files.packagePath(for: conversationID), !relPath.isEmpty {
            resolvedPackageURL = root.appendingPathComponent(relPath, isDirectory: true)
        } else if let conv = manager.lookupConversation(identifier: conversationID) {
            resolvedPackageURL = FDConvStore.packageURL(conversationId: conv.id, creation: conv.creation, root: root)
        } else {
            resolvedPackageURL = nil
        }

        guard let packageURL = resolvedPackageURL else {
            return known == .described ? FDConvDisplayRows.Rows() : nil
        }

        if Thread.isMainThread, DataAreaQueue.forbidsMainThreadWaits {
            return known == .described ? FDConvDisplayRows.Rows() : nil
        }

        let readOutcome: FDConvDisplayRows.Rows? = try? DataAreaQueue.conversation(conversationID).run("read conversation \(conversationID)") {
            switch FDConvStore.packageStatus(of: packageURL) {
            case .downloaded:
                let jsonlURL = ConversationPackage.jsonlURL(package: packageURL)
                let data = try DataAreaFiles.read(jsonlURL)
                let contents = ConversationFileContents.parse(data)
                let tree = ConversationTree(contents: contents)
                let resolvedId = entry?.id ?? contents.header?.id ?? conversationID
                return FDConvDisplayRows.rows(
                    of: tree,
                    conversationId: resolvedId,
                    emptyMessage: String(localized: "Empty message."),
                    attachmentData: { _ in nil },
                )
            case .notDownloaded:
                return FDConvDisplayRows.Rows()
            case .missing:
                return known == .described ? FDConvDisplayRows.Rows() : nil
            }
        }
        return readOutcome ?? (known == .described ? FDConvDisplayRows.Rows() : nil)
    }

    private static func messageTextRecords(
        from rows: FDConvDisplayRows.Rows,
        conversationID: Conversation.ID,
        includesReasoning: Bool,
        hidesEmptyAndFailedReplies: Bool,
    ) -> [MessageTextRecord] {
        let filter = hidesEmptyAndFailedReplies ? hiddenReplies : nil
        return rows.messages.compactMap { message -> MessageTextRecord? in
            guard chatRoles.contains(message.role) else { return nil }
            let hasAttachments = !(rows.attachments[message.objectId]?.isEmpty ?? true)
            if message.role == .assistant, let filter {
                if filter.hidesAssistantReply(
                    document: message.document,
                    reasoningContent: message.reasoningContent,
                    hasAttachments: hasAttachments,
                    showingReasoning: includesReasoning,
                ) {
                    return nil
                }
            }
            var document = message.document
            if message.role == .assistant, let filter, filter.isEmptyReply(document) {
                document = ""
            }
            return MessageTextRecord(
                id: message.objectId,
                conversationId: conversationID,
                role: message.role,
                creation: message.creation,
                document: document,
                reasoningContent: includesReasoning ? message.reasoningContent : "",
            )
        }
    }

    private static func extractAttachmentNames(from rows: FDConvDisplayRows.Rows, forMessages messageIDs: [Message.ID]) -> [Message.ID: [String]] {
        let wanted = Set(messageIDs)
        var result: [Message.ID: [String]] = [:]
        for (messageId, attachments) in rows.attachments where wanted.contains(messageId) {
            let names = attachments.map { attachment -> String in
                let name = attachment.name.trimmingCharacters(in: .whitespacesAndNewlines)
                let type = attachment.type.trimmingCharacters(in: .whitespacesAndNewlines)
                return name.isEmpty ? type : name
            }
            if !names.isEmpty { result[messageId] = names }
        }
        return result
    }

    struct TranscriptOptions {
        var includesReasoning = true
        var attachmentNames: [Message.ID: [String]] = [:]
        var dateFormatter: DateFormatter = ConversationArchive.shortDateFormatter()
    }

    static func shortDateFormatter() -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = .current
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        return formatter
    }

    /// What separates the title and the messages in a transcript.
    static let transcriptSeparator = "\n\n"

    static func transcript(title: String, messages: [some ConversationTextEntry], options: TranscriptOptions = .init()) -> String {
        var transcript: [String] = title.nilIfEmpty.map { ["# \($0)"] } ?? []
        for message in messages {
            transcript.append(transcriptEntry(for: message, options: options))
        }
        return transcript.joined(separator: transcriptSeparator)
    }

    /// One message as a transcript shows it: the role and time in bold, then its text, reasoning and attachment names.
    static func transcriptEntry(for message: some ConversationTextEntry, options: TranscriptOptions) -> String {
        let role = message.role == .user ? String(localized: "User") : String(localized: "Assistant")
        var parts: [String] = []
        if let content = message.document.nilIfEmpty { parts.append(content) }
        if options.includesReasoning, message.role == .assistant, let reasoning = message.reasoningContent.nilIfEmpty {
            parts.append(String(localized: "(Reasoning) \(reasoning)"))
        }
        if let names = options.attachmentNames[message.id], !names.isEmpty {
            let list = names.map { $0.nilIfEmpty ?? String(localized: "Attachment") }.joined(separator: ", ")
            parts.append(String(localized: "Attachments: \(list)"))
        }
        return "**\(role)** [\(options.dateFormatter.string(from: message.creation))]\n\(parts.joined(separator: "\n\n"))"
    }

    /// The newest assistant reply that has content; falls back to its reasoning only when `includesReasoning` is set.
    static func latestReply(in messages: [some ConversationTextEntry], includesReasoning: Bool = true) -> String? {
        for message in messages.filter({ $0.role == .assistant }).reversed() {
            let document = message.document.nilIfEmpty
            if let document, !MessageListView.emptyReplyPlaceholders.contains(document) { return document }
            if includesReasoning, let reasoning = message.reasoningContent.nilIfEmpty { return reasoning }
            if let document { return document }
        }
        return nil
    }
}

extension Message {
    func matches(keyword: String) -> Bool {
        let lower = keyword.lowercased()
        return document.lowercased().contains(lower) || reasoningContent.lowercased().contains(lower)
    }
}
