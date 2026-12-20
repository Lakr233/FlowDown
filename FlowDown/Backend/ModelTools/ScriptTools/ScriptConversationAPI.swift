import Foundation
import ScriptRuntime
import Storage

/// The `FlowDown` global a `flowdown_script` run reads saved conversations through.
/// Every function runs on the script's own thread, never the main thread, reads through
/// `ConversationToolsShared`, and returns plain values the script receives as JavaScript objects and arrays,
/// so one run can list, search and read. Bad arguments come back as thrown errors.
final class ScriptConversationAPI: @unchecked Sendable {
    static let globalName = "FlowDown"
    /// How long before the run's time limit a search hands back what it found, at most half the time left.
    static let searchReserve: TimeInterval = 1

    struct ListRequest: Equatable {
        let limit: Int
        let includeCurrent: Bool
        let favoritesOnly: Bool
    }

    struct SearchRequest: Equatable {
        let query: String
        let terms: [String]
        let limit: Int
        let includeCurrent: Bool
    }

    struct ReadRequest: Equatable {
        let conversationID: Conversation.ID
        let mode: ConversationReadMode
        let offset: Int
        let maxLength: Int
        let includeReasoning: Bool
    }

    /// The conversation the script runs from; left out of list and search unless asked for.
    let currentID: Conversation.ID?
    let timeZone: TimeZone
    private let digests: @Sendable () -> [ConversationDigest]
    private let searchMessages: @Sendable (Conversation.ID) -> [MessageTextRecord]
    private let usesDefaultSearchMessages: Bool
    private let lock = NSLock()
    private var answered = false

    /// `digests` and `searchMessages` are what list and search read; tests pass their own.
    init(
        currentID: Conversation.ID?,
        timeZone: TimeZone = .current,
        digests: @escaping @Sendable () -> [ConversationDigest] = { ConversationToolsShared.loadDigests() },
        searchMessages: (@Sendable (Conversation.ID) -> [MessageTextRecord])? = nil,
    ) {
        self.currentID = currentID
        self.timeZone = timeZone
        self.digests = digests
        usesDefaultSearchMessages = (searchMessages == nil)
        self.searchMessages = searchMessages ?? {
            ConversationArchive.chatMessageTexts(in: $0, includesReasoning: false, hidesEmptyAndFailedReplies: true)
        }
    }

    /// Whether a call returned a conversation (a non-empty list, a search with matches, or a read), so the output should remind the model to link what it cites.
    var returnedConversations: Bool { lock.withLock { answered } }

    var functions: [String: ScriptHostBlock] {
        [
            "listConversations": { call in
                self.respond(cites: { (items: [[String: Any]]) in !items.isEmpty }) { try self.list(call.arguments) { call.shouldStop } }
            },
            "searchConversations": { call in
                self.respond(cites: { (result: [String: Any]) in !((result["matches"] as? [Any])?.isEmpty ?? true) }) {
                    try self.search(call.arguments, deadline: Self.searchDeadline(timeRemaining: call.timeRemaining)) { call.isCancelled }
                }
            },
            "readConversation": { call in
                self.respond(cites: { (_: [String: Any]) in true }) { try self.read(call.arguments) { call.shouldStop } }
            },
        ]
    }

    private func respond<Value>(cites: (Value) -> Bool, _ work: () throws -> Value) -> Any? {
        do {
            let value = try work()
            if cites(value) { lock.withLock { answered = true } }
            return value
        } catch {
            return error as NSError
        }
    }

    /// The search's own time budget, cut short so it ends `searchReserve` (at most half the time left) before the run's
    /// time limit: a slow search then returns what it found with `stoppedEarly` instead of the run being stopped under it.
    static func searchDeadline(timeRemaining: TimeInterval, now: Date = .now) -> Date {
        let remaining = max(timeRemaining, 0)
        return now.addingTimeInterval(min(ConversationSearch.timeBudget, remaining - min(searchReserve, remaining / 2)))
    }

    // MARK: Storage

    /// Gives up between summaries once `shouldStop` says the run is over.
    func list(_ arguments: [Any], shouldStop: () -> Bool = { false }) throws -> [[String: Any]] {
        let request = try Self.parseList(arguments)
        let selected = ConversationRecents.select(
            digests(), currentID: currentID,
            includeCurrent: request.includeCurrent, favoritesOnly: request.favoritesOnly, limit: request.limit,
        )
        var summaries: [Conversation.ID: String] = [:]
        for digest in selected {
            if shouldStop() { throw Self.stoppedError }
            summaries[digest.id] = ConversationToolsShared.summary(for: digest.id)
        }
        return Self.listResult(selected, summaries: summaries, currentID: currentID, timeZone: timeZone)
    }

    /// Stops between conversations, and every few dozen messages inside a long one, at `deadline` or once `isCancelled`,
    /// and then returns what it found so far with `stoppedEarly`.
    func search(_ arguments: [Any], deadline: Date = .now.addingTimeInterval(ConversationSearch.timeBudget), isCancelled: () -> Bool = { false }) throws -> [String: Any] {
        let request = try Self.parseSearch(arguments)
        let candidateIndexMatches: Set<String>?
        let indexedFileIds: Set<String>
        let openFileIds: Set<String>
        if usesDefaultSearchMessages,
           ConversationSessionManager.usesConversationFile(),
           let index = ConversationManager.shared.files.activeIndex
        {
            candidateIndexMatches = try? index.searchConversationIds(matchingAllTerms: request.terms)
            indexedFileIds = ConversationManager.shared.files.indexedConversationIds()
            openFileIds = ConversationSessionManager.shared.cachedConversationFileIDsSnapshot()
        } else {
            candidateIndexMatches = nil
            indexedFileIds = []
            openFileIds = []
        }

        let outcome = ConversationSearch.search(
            digests(), terms: request.terms, currentID: currentID,
            includeCurrent: request.includeCurrent, limit: request.limit, deadline: deadline, isCancelled: isCancelled,
            messages: { id in
                let lower = id.lowercased()
                if let candidateIndexMatches,
                   indexedFileIds.contains(lower),
                   !openFileIds.contains(lower),
                   !candidateIndexMatches.contains(lower)
                {
                    return []
                }
                return self.searchMessages(id)
            },
        )
        return Self.searchResult(outcome, request: request, timeZone: timeZone)
    }

    /// Gives up between messages once `shouldStop` says the run is over.
    func read(_ arguments: [Any], shouldStop: () -> Bool = { false }) throws -> [String: Any] {
        let request = try Self.parseRead(arguments)
        guard let conversation = ConversationManager.shared.lookupConversation(identifier: request.conversationID) else { throw Self.notFoundError }
        let (messages, attachments) = ConversationArchive.chatMessageTextsAndAttachmentNames(
            in: conversation.id,
            includesReasoning: request.includeReasoning,
            hidesEmptyAndFailedReplies: true,
        )
        if shouldStop() { throw Self.stoppedError }
        let digest = ConversationDigest(conversation: conversation, messages: messages)
        return try Self.readResult(digest: digest, messages: messages, attachmentNames: attachments, request: request, timeZone: timeZone, shouldStop: shouldStop).value
    }

    // MARK: Arguments

    static func failure(_ message: String) -> NSError {
        NSError(domain: "FlowDownScript", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    static var notFoundError: NSError { failure(String(localized: "Conversation not found. It may have been deleted.")) }
    /// Never reaches the script: the run is over, and the bridge reports it as stopped.
    static var stoppedError: NSError { failure("The run was stopped") }

    /// The options object a function takes after its positional arguments; unknown names are refused so a typo does not pass silently.
    struct Options {
        let values: [String: Any]

        init(_ arguments: [Any], at index: Int, of function: String, allowing allowed: [String]) throws {
            let raw = index < arguments.count ? arguments[index] : NSNull()
            if raw is NSNull {
                values = [:]
                return
            }
            let names = allowed.joined(separator: ", ")
            guard let object = raw as? [String: Any] else {
                throw ScriptConversationAPI.failure(String(localized: "The options of \(function) must be an object with any of: \(names)."))
            }
            if let unknown = object.keys.sorted().first(where: { !allowed.contains($0) }) {
                throw ScriptConversationAPI.failure(String(localized: "\(function) has no option \"\(unknown)\". Use any of: \(names)."))
            }
            values = object.filter { !($0.value is NSNull) }
        }

        func bool(_ key: String) throws -> Bool? {
            guard let value = values[key] else { return nil }
            guard let number = value as? NSNumber, number.isBool else { throw ScriptConversationAPI.failure(String(localized: "\(key) must be a boolean.")) }
            return number.boolValue
        }

        /// A whole number; one beyond `Int`, such as 2 ** 63, counts as `Int.min` or `Int.max`, which the callers' ranges and checks then handle.
        func int(_ key: String, min: Int? = nil, error: @autoclosure () -> String) throws -> Int? {
            guard let value = values[key] else { return nil }
            guard let number = ModelToolArguments.extractSaturatingInt(value), min.map({ number >= $0 }) ?? true else { throw ScriptConversationAPI.failure(error()) }
            return number
        }

        func string(_ key: String) throws -> String? {
            guard let value = values[key] else { return nil }
            guard let text = value as? String else { throw ScriptConversationAPI.failure(String(localized: "\(key) must be a string.")) }
            return text.nilIfEmpty
        }

        func limit(default value: Int, range: ClosedRange<Int>) throws -> Int {
            let raw = try int("limit", error: String(localized: "limit must be an integer.")) ?? value
            return Swift.min(Swift.max(raw, range.lowerBound), range.upperBound)
        }
    }

    /// `FlowDown.listConversations({limit, includeCurrent, favoritesOnly})`
    static func parseList(_ arguments: [Any]) throws -> ListRequest {
        let options = try Options(arguments, at: 0, of: "listConversations", allowing: ["limit", "includeCurrent", "favoritesOnly"])
        return try ListRequest(
            limit: options.limit(default: ConversationRecents.defaultLimit, range: ConversationRecents.limitRange),
            includeCurrent: options.bool("includeCurrent") ?? false,
            favoritesOnly: options.bool("favoritesOnly") ?? false,
        )
    }

    /// `FlowDown.searchConversations(query, {limit, includeCurrent})`
    static func parseSearch(_ arguments: [Any]) throws -> SearchRequest {
        guard let query = (arguments.first as? String)?.nilIfEmpty else {
            throw failure(String(localized: "searchConversations needs a query string, such as searchConversations('price')."))
        }
        let options = try Options(arguments, at: 1, of: "searchConversations", allowing: ["limit", "includeCurrent"])
        return try SearchRequest(
            query: query, terms: ConversationSearch.terms(from: query),
            limit: options.limit(default: ConversationSearch.defaultLimit, range: ConversationSearch.limitRange),
            includeCurrent: options.bool("includeCurrent") ?? false,
        )
    }

    /// What `readConversation` reads from an object: a list or search item by its `id`, a search hit by its `url` or `link`.
    static let readTargetKeys = ["id", "conversationId", "url", "link"]

    /// `FlowDown.readConversation(idOrLink, {mode, offset, maxLength, includeReasoning})`; an item or hit from the list or search results works as the first argument too.
    static func parseRead(_ arguments: [Any]) throws -> ReadRequest {
        let target = arguments.first
        let fromObject = (target as? [String: Any]).flatMap { object in
            readTargetKeys.lazy.compactMap { (object[$0] as? String)?.nilIfEmpty }.first
        }
        guard let raw = ((target as? String) ?? fromObject)?.nilIfEmpty else {
            throw failure(String(localized: "readConversation needs a conversation id or link, such as readConversation(list[0].id)."))
        }
        guard let conversationID = ConversationLink.conversationID(fromArgument: raw) else { throw notFoundError }
        let options = try Options(arguments, at: 1, of: "readConversation", allowing: ["mode", "offset", "maxLength", "includeReasoning"])
        var mode = ConversationReadMode.all
        if let rawMode = try options.string("mode") {
            let normalized = rawMode.lowercased() == "lastreply" ? ConversationReadMode.lastReply.rawValue : rawMode.lowercased()
            guard let parsed = ConversationReadMode(rawValue: normalized) else {
                throw failure(String(localized: "Invalid mode. Use \"last_reply\", \"all\", or \"paged\"."))
            }
            mode = parsed
        }
        let offset = try options.int("offset", min: 0, error: String(localized: "offset must be an integer 0 or greater.")) ?? 0
        let range = ConversationReader.lengthRange
        let fallback = mode == .paged ? ConversationReader.defaultPagedLength : range.upperBound
        let maxLength = try options.int("maxLength", error: String(localized: "maxLength must be an integer."))
            .map { min(max($0, range.lowerBound), range.upperBound) } ?? fallback
        let includeReasoning = try options.bool("includeReasoning") ?? false
        return ReadRequest(conversationID: conversationID, mode: mode, offset: offset, maxLength: maxLength, includeReasoning: includeReasoning)
    }

    // MARK: Results

    /// What every result says about a conversation: `link` is the Markdown link to cite, `url` the bare address.
    static func fields(of digest: ConversationDigest, timeZone: TimeZone) -> [String: Any] {
        [
            "id": digest.id,
            "title": ConversationToolsShared.clippedTitle(digest.title),
            "link": digest.link,
            "url": digest.url(),
            "lastActive": ConversationToolsShared.timestamp(digest.lastActivity, timeZone: timeZone),
            "messageCount": digest.messageCount,
            "favorite": digest.isFavorite,
        ]
    }

    static func listResult(
        _ digests: [ConversationDigest], summaries: [Conversation.ID: String], currentID: Conversation.ID?, timeZone: TimeZone = .current,
    ) -> [[String: Any]] {
        digests.map { digest in
            var item = fields(of: digest, timeZone: timeZone)
            if let summary = summaries[digest.id] { item["summary"] = summary }
            if digest.id == currentID { item["current"] = true }
            return item
        }
    }

    static func searchResult(_ outcome: ConversationSearchOutcome, request: SearchRequest, timeZone: TimeZone = .current) -> [String: Any] {
        let matches: [[String: Any]] = outcome.matches.map { match in
            var item = fields(of: match.digest, timeZone: timeZone)
            item["titleMatches"] = match.titleMatched
            item["matchingMessages"] = match.matchingMessages
            item["hits"] = match.hits.map { hit -> [String: Any] in
                [
                    "messageId": hit.messageID,
                    "role": hit.role == .user ? "user" : "assistant",
                    "time": ConversationToolsShared.timestamp(hit.creation, timeZone: timeZone),
                    "snippet": hit.snippet,
                    "link": match.digest.link(toMessage: hit.messageID),
                    "url": match.digest.url(toMessage: hit.messageID),
                ]
            }
            return item
        }
        return [
            "query": request.query,
            "matches": matches,
            "searchedConversations": outcome.scannedConversations,
            "totalConversations": outcome.totalConversations,
            "stoppedEarly": outcome.stoppedEarly,
            "note": searchNote(outcome, request: request),
        ]
    }

    static func searchNote(_ outcome: ConversationSearchOutcome, request: SearchRequest) -> String {
        let scope = request.includeCurrent ? "" : ", not counting the current conversation"
        guard !outcome.matches.isEmpty else {
            var text = "No conversations matched \"\(request.query)\" (searched \(outcome.scannedConversations) of \(outcome.totalConversations) conversations\(scope))."
            text += outcome.stoppedEarly ? " The search stopped early to stay responsive; try more specific keywords." : " Try other or fewer keywords."
            return text
        }
        var text = "Searched \(outcome.scannedConversations) of \(outcome.totalConversations) conversations\(scope)."
        if outcome.stoppedEarly {
            text += " The search stopped early to stay responsive, so older conversations were not checked."
        } else if outcome.matches.count >= request.limit, outcome.scannedConversations < outcome.totalConversations {
            text += " Older conversations may match too; raise limit to see them."
        }
        return text
    }

    /// The text is cut to `maxLength` characters and to `ConversationReader.maxBodyBytes` as JSON writes it, so one result
    /// stays within 64 KB however many quotes and line breaks it holds. The transcript is built one message at a time and
    /// only the messages the requested window touches are kept, so paging through a long conversation never joins all of it.
    static func readResult(
        digest: ConversationDigest, messages: [MessageTextRecord], attachmentNames: [Message.ID: [String]], request: ReadRequest,
        timeZone: TimeZone = .current, shouldStop: () -> Bool = { false },
    ) throws -> (value: [String: Any], slice: ConversationTextSlice) {
        let slice: ConversationTextSlice
        var emptyNote: String?
        switch request.mode {
        case .lastReply:
            let text = ConversationArchive.latestReply(in: messages, includesReasoning: request.includeReasoning) ?? ""
            if text.isEmpty { emptyNote = "This conversation has no assistant reply yet." }
            slice = ConversationReader.slice(text, offset: request.offset, maxCharacters: request.maxLength)
        case .all, .paged:
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = timeZone
            formatter.dateFormat = "yyyy-MM-dd HH:mm"
            let options = ConversationArchive.TranscriptOptions(includesReasoning: request.includeReasoning, attachmentNames: attachmentNames, dateFormatter: formatter)
            var slicer = ConversationReader.PieceSlicer(offset: request.offset, maxCharacters: request.maxLength)
            for (index, message) in messages.enumerated() {
                if shouldStop() { throw stoppedError }
                let entry = ConversationArchive.transcriptEntry(for: message, options: options)
                slicer.append(index < messages.count - 1 ? entry + ConversationArchive.transcriptSeparator : entry)
            }
            slice = slicer.slice()
            if messages.isEmpty { emptyNote = "This conversation has no messages yet." }
        }
        var value = fields(of: digest, timeZone: timeZone)
        value["mode"] = request.mode.rawValue
        value["text"] = slice.text
        value["offset"] = slice.startOffset
        value["endOffset"] = slice.endOffset
        value["totalLength"] = slice.totalLength
        value["nextOffset"] = slice.nextOffset.map { $0 as Any } ?? NSNull()
        if let note = emptyNote ?? ConversationReader.pagingNote(for: slice, mode: request.mode) { value["note"] = note }
        return (value, slice)
    }
}
