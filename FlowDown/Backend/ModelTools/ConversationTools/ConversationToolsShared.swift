import ChatClientKit
import ConfigurableKit
import Foundation
import Storage

/// Built-in tools that read saved conversations; they read user data, so they ask first under Require Confirmation.
protocol ConversationModelTool: ConfigurableModelTool {}

extension ConversationModelTool {
    var access: ModelToolAccess { .privateData }
    var group: ModelToolGroup? { .conversations }
}

/// What the conversation tools know about one saved conversation, copied out of storage so it can cross threads.
struct ConversationDigest: Sendable, Equatable {
    let id: Conversation.ID
    let title: String
    let creation: Date
    let isFavorite: Bool
    let messageCount: Int
    let lastActivity: Date

    init(id: Conversation.ID, title: String, creation: Date, isFavorite: Bool, messageCount: Int, lastActivity: Date) {
        self.id = id
        self.title = title
        self.creation = creation
        self.isFavorite = isFavorite
        self.messageCount = messageCount
        self.lastActivity = lastActivity
    }

    init(conversation: Conversation, activity: ConversationMessageActivity?) {
        self.init(
            outline: .init(id: conversation.id, title: conversation.title, creation: conversation.creation, isFavorite: conversation.isFavorite),
            activity: activity,
        )
    }

    init(outline: ConversationOutline, activity: ConversationMessageActivity?) {
        self.init(
            id: outline.id, title: outline.title, creation: outline.creation, isFavorite: outline.isFavorite,
            messageCount: activity?.messageCount ?? 0, lastActivity: max(outline.creation, activity?.latestMessage ?? .distantPast),
        )
    }

    init(conversation: Conversation, messages: [MessageTextRecord]) {
        let activity = messages.map(\.creation).max().map { ConversationMessageActivity(messageCount: messages.count, latestMessage: $0) }
        self.init(conversation: conversation, activity: activity)
    }

    var link: String { link(toMessage: nil) }

    /// With a message id the link also scrolls the opened conversation to that message.
    func link(toMessage messageID: Message.ID?) -> String {
        ConversationLink.markdown(title: ConversationToolsShared.clippedTitle(title), conversationID: id, messageID: messageID)
    }
}

enum ConversationToolsShared {
    static let maxTitleLength = 200

    static let linkInstruction = """
    Show every conversation you mention to the user as a Markdown link, copied from its "link" line (for example [Title](flowdown://conversation/<id>)), so the user can tap it to open that conversation. Say when it was last active.
    """

    static let messageLinkInstruction = """
    Show every conversation you mention to the user as a Markdown link copied from the results, so the user can tap it to open that conversation. When you refer to a specific excerpt, prefer the "message link" under that excerpt (for example [Title](flowdown://conversation/<id>?message=<message id>)); it also scrolls to that message. Otherwise use the conversation's "link" line. Say when it was said.
    """

    /// Runs storage scans off the main thread; cancelling the calling task cancels the scan.
    static func runDetached<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        let task = Task.detached(priority: .userInitiated) { try work() }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    /// Active conversations with at least one chat message, newest activity first.
    /// Reads only the describing columns and lets the database count the messages, so it stays quick with many conversations.
    /// Counts only what the tools show: failed replies and assistant turns with nothing to show are left out.
    static func loadDigests() -> [ConversationDigest] {
        let activity = ConversationArchive.chatMessageActivity(hidesEmptyAndFailedReplies: true)
        return sortedByActivity(sdb.conversationOutlines().map { ConversationDigest(outline: $0, activity: activity[$0.id]) }.filter { $0.messageCount > 0 })
    }

    static func sortedByActivity(_ digests: [ConversationDigest]) -> [ConversationDigest] {
        digests.sorted {
            if $0.lastActivity != $1.lastActivity { return $0.lastActivity > $1.lastActivity }
            if $0.creation != $1.creation { return $0.creation > $1.creation }
            return $0.id < $1.id
        }
    }

    static func summary(for conversationID: Conversation.ID, maxLength: Int = 400) -> String? {
        guard let text = (try? sdb.getSummary(forConversation: conversationID))?.summary.nilIfEmpty else { return nil }
        let collapsed = text.collapsedWhitespace
        return collapsed.count > maxLength ? String(collapsed.prefix(maxLength)) + "…" : collapsed
    }

    static func clippedTitle(_ title: String) -> String {
        let display = ConversationLink.displayTitle(title).collapsedWhitespace
        return display.count > maxTitleLength ? String(display.prefix(maxTitleLength)) + "…" : display
    }

    static func timestamp(_ date: Date, timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: date)
    }

    static func describe(_ digest: ConversationDigest, timeZone: TimeZone = .current) -> [String] {
        var lines = [
            "link: \(digest.link)",
            "id: \(digest.id)",
            "last active: \(timestamp(digest.lastActivity, timeZone: timeZone))",
            "messages: \(digest.messageCount)",
        ]
        if digest.isFavorite { lines.append("favorite: yes") }
        return lines
    }

    static func currentConversationID(_ context: ModelToolContext) -> Conversation.ID? { context.session?.id }

    static func boolArgument(_ arguments: ModelToolArguments, _ key: String, default value: Bool, error: @autoclosure () -> String) throws -> Bool {
        try arguments.presentBool(key, error: error()) ?? value
    }

    static func limitArgument(_ arguments: ModelToolArguments, default value: Int, range: ClosedRange<Int>) throws -> Int {
        let raw = try arguments.presentInt("limit", error: String(localized: "limit must be an integer.")) ?? value
        return min(max(raw, range.lowerBound), range.upperBound)
    }
}

// MARK: - Recent Conversations

enum ConversationRecents {
    static let defaultLimit = 10
    static let limitRange = 1 ... 50

    /// Most recently active conversations; without the current one, the first entry is the neighbouring conversation.
    static func select(
        _ digests: [ConversationDigest], currentID: Conversation.ID?, includeCurrent: Bool, favoritesOnly: Bool, limit: Int,
    ) -> [ConversationDigest] {
        let candidates = ConversationToolsShared.sortedByActivity(digests).filter { digest in
            (includeCurrent || digest.id != currentID) && (!favoritesOnly || digest.isFavorite)
        }
        return Array(candidates.prefix(max(limit, 0)))
    }

    static func neighbour(of currentID: Conversation.ID?, in digests: [ConversationDigest]) -> ConversationDigest? {
        select(digests, currentID: currentID, includeCurrent: false, favoritesOnly: false, limit: 1).first
    }
}

// MARK: - Search

struct ConversationSearchHit: Sendable, Equatable {
    let messageID: Message.ID
    let role: Message.Role
    let creation: Date
    let snippet: String
}

struct ConversationSearchMatch: Sendable, Equatable {
    let digest: ConversationDigest
    let titleMatched: Bool
    let hits: [ConversationSearchHit]
    let matchingMessages: Int
}

struct ConversationSearchOutcome: Sendable, Equatable {
    var matches: [ConversationSearchMatch] = []
    var scannedConversations = 0
    var totalConversations = 0
    var stoppedEarly = false
}

enum ConversationSearch {
    static let defaultLimit = 5
    static let limitRange = 1 ... 20
    static let maxHitsPerConversation = 3
    static let contextLength = 80
    static let maxTerms = 8
    static let timeBudget: TimeInterval = 10
    static let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]

    /// Space-separated keywords; a message or title matches when it contains all of them.
    static func terms(from query: String) -> [String] {
        var seen = Set<String>()
        let terms = query.split(whereSeparator: \.isWhitespace).map(String.init).filter { seen.insert($0.lowercased()).inserted }
        return Array(terms.prefix(maxTerms))
    }

    static func matches(_ text: String, terms: [String]) -> Bool {
        !terms.isEmpty && terms.allSatisfy { text.range(of: $0, options: options) != nil }
    }

    /// The text around the first keyword hit, with up to `context` characters on each side and whitespace collapsed.
    static func snippet(in text: String, terms: [String], context: Int = contextLength) -> String? {
        guard matches(text, terms: terms) else { return nil }
        let first = terms.compactMap { text.range(of: $0, options: options) }.min { $0.lowerBound < $1.lowerBound }
        guard let range = first else { return nil }
        let start = text.index(range.lowerBound, offsetBy: -context, limitedBy: text.startIndex) ?? text.startIndex
        let end = text.index(range.upperBound, offsetBy: context, limitedBy: text.endIndex) ?? text.endIndex
        var excerpt = String(text[start ..< end]).collapsedWhitespace
        if start > text.startIndex { excerpt = "…" + excerpt }
        if end < text.endIndex { excerpt += "…" }
        return excerpt
    }

    /// How many messages to scan between checks of the deadline and cancellation inside one conversation.
    static let stopCheckInterval = 64

    /// Up to `maxHits` of the newest matching messages, oldest first, and how many messages matched.
    /// Scans newest first and checks `shouldStop` as it goes; `complete` is false when it stopped before the oldest message.
    static func hits(
        in messages: [MessageTextRecord], terms: [String], maxHits: Int = maxHitsPerConversation, shouldStop: () -> Bool = { false },
    ) -> (hits: [ConversationSearchHit], total: Int, complete: Bool) {
        var newest: [ConversationSearchHit] = []
        var total = 0
        for (scanned, message) in messages.reversed().enumerated() {
            if scanned > 0, scanned.isMultiple(of: stopCheckInterval), shouldStop() { return (Array(newest.reversed()), total, false) }
            guard let excerpt = Self.snippet(in: message.document, terms: terms) else { continue }
            total += 1
            if newest.count < maxHits {
                newest.append(ConversationSearchHit(messageID: message.id, role: message.role, creation: message.creation, snippet: excerpt))
            }
        }
        return (Array(newest.reversed()), total, true)
    }

    /// Scans conversations newest first and stops once `limit` conversations matched, the deadline passed, or the scan was cancelled.
    static func search(
        _ digests: [ConversationDigest],
        terms: [String],
        currentID: Conversation.ID?,
        includeCurrent: Bool,
        limit: Int,
        deadline: Date = .now.addingTimeInterval(timeBudget),
        now: () -> Date = { .now },
        isCancelled: () -> Bool = { Task.isCancelled },
        messages: (Conversation.ID) -> [MessageTextRecord],
    ) -> ConversationSearchOutcome {
        let candidates = ConversationToolsShared.sortedByActivity(digests).filter { includeCurrent || $0.id != currentID }
        var outcome = ConversationSearchOutcome(totalConversations: candidates.count)
        guard !terms.isEmpty else { return outcome }
        for digest in candidates {
            if outcome.matches.count >= limit { break }
            if isCancelled() || !(now() < deadline) {
                outcome.stoppedEarly = true
                break
            }
            outcome.scannedConversations += 1
            let titleMatched = matches(digest.title, terms: terms)
            let found = hits(in: messages(digest.id), terms: terms) { isCancelled() || !(now() < deadline) }
            if titleMatched || found.total > 0 {
                outcome.matches.append(.init(digest: digest, titleMatched: titleMatched, hits: found.hits, matchingMessages: found.total))
            }
            if !found.complete {
                outcome.stoppedEarly = true
                break
            }
        }
        return outcome
    }
}

// MARK: - Reading

enum ConversationReadMode: String, CaseIterable {
    case lastReply = "last_reply"
    case all
    case paged
}

struct ConversationTextSlice: Equatable {
    let text: String
    let startOffset: Int
    let endOffset: Int
    let totalLength: Int
    var nextOffset: Int? { endOffset < totalLength ? endOffset : nil }
}

enum ConversationReader {
    /// Upper bound for one tool result, in UTF-8 bytes.
    static let maxOutputBytes = 64 * 1024
    /// Room left for the conversation text after the header, paging note, and link instruction.
    static let maxBodyBytes = 60 * 1024
    static let defaultPagedLength = 24000
    static let lengthRange = 1000 ... 60000

    /// Characters `[offset, offset + maxCharacters)` of `text`, cut earlier if they would exceed `maxBytes` of UTF-8.
    static func slice(_ text: String, offset: Int, maxCharacters: Int, maxBytes: Int = maxBodyBytes) -> ConversationTextSlice {
        let total = text.count
        let start = min(max(offset, 0), total)
        guard let startIndex = text.index(text.startIndex, offsetBy: start, limitedBy: text.endIndex) else {
            return .init(text: "", startOffset: total, endOffset: total, totalLength: total)
        }
        var index = startIndex
        var characters = 0
        var bytes = 0
        while index < text.endIndex, characters < maxCharacters {
            let size = text[index].utf8.count
            if bytes + size > maxBytes { break }
            bytes += size
            characters += 1
            index = text.index(after: index)
        }
        return .init(text: String(text[startIndex ..< index]), startOffset: start, endOffset: start + characters, totalLength: total)
    }

    static func pagingNote(for slice: ConversationTextSlice, mode: ConversationReadMode) -> String? {
        if slice.totalLength > 0, slice.startOffset >= slice.totalLength {
            return "Offset \(slice.startOffset) is past the end of the text (\(slice.totalLength) characters total)."
        }
        if let next = slice.nextOffset {
            let continueMode = mode == .lastReply ? "last_reply" : "paged"
            return "Showing characters \(slice.startOffset)-\(slice.endOffset) of \(slice.totalLength). Call read_conversation again with mode=\(continueMode) and offset=\(next) to continue."
        }
        if slice.startOffset > 0 { return "Showing characters \(slice.startOffset)-\(slice.endOffset) of \(slice.totalLength) (end of text)." }
        return nil
    }

    /// Slices `text` so that the whole tool result, header and notes included, stays within `maxOutputBytes`.
    static func render(
        digest: ConversationDigest, mode: ConversationReadMode, text: String, offset: Int, maxCharacters: Int,
        emptyNote: String? = nil, timeZone: TimeZone = .current,
    ) -> (output: String, slice: ConversationTextSlice) {
        let content = mode == .lastReply ? "latest assistant reply" : "transcript"
        let header = (["conversation: \(ConversationToolsShared.clippedTitle(digest.title))"] + ConversationToolsShared.describe(digest, timeZone: timeZone) + ["content: \(content)"])
            .joined(separator: "\n")
        func assemble(_ body: String, note: String?) -> String {
            var sections = [header]
            if let emptyNote { sections.append(emptyNote) } else if !body.isEmpty { sections.append("---\n\(body)\n---") }
            if let note { sections.append(note) }
            sections.append(ConversationToolsShared.linkInstruction)
            return sections.joined(separator: "\n\n")
        }
        let reserve = assemble("-", note: String(repeating: "-", count: 320)).utf8.count
        let window = Self.slice(text, offset: offset, maxCharacters: maxCharacters, maxBytes: max(0, min(maxBodyBytes, maxOutputBytes - reserve)))
        return (assemble(window.text, note: pagingNote(for: window, mode: mode)), window)
    }
}
