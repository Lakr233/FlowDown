import Foundation
import ScriptRuntime
import Storage

/// The `FlowDown` global a FlowDown Script reads saved conversations through.
/// Every function runs on the script's own thread, never the main thread, reads through
/// `ConversationToolsShared`, and returns plain values the script receives as JavaScript objects and arrays,
/// so one run can list, search and read. Bad arguments come back as thrown errors.
final class ScriptConversationAPI: @unchecked Sendable {
    static let globalName = "FlowDown"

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
    private let lock = NSLock()
    private var answered = false

    init(currentID: Conversation.ID?, timeZone: TimeZone = .current) {
        self.currentID = currentID
        self.timeZone = timeZone
    }

    /// Whether a call returned conversations, so the result should remind the model to link what it cites.
    var returnedConversations: Bool { lock.withLock { answered } }

    var functions: [String: ScriptHostBlock] {
        [
            "listConversations": { call in self.respond { try self.list(call.arguments) } },
            "searchConversations": { call in self.respond { try self.search(call.arguments) { call.shouldStop } } },
            "readConversation": { call in self.respond { try self.read(call.arguments) } },
        ]
    }

    private func respond(_ work: () throws -> Any) -> Any? {
        do {
            let value = try work()
            lock.withLock { answered = true }
            return value
        } catch {
            return error as NSError
        }
    }

    // MARK: Storage

    func list(_ arguments: [Any]) throws -> [[String: Any]] {
        let request = try Self.parseList(arguments)
        let selected = ConversationRecents.select(
            ConversationToolsShared.loadDigests(), currentID: currentID,
            includeCurrent: request.includeCurrent, favoritesOnly: request.favoritesOnly, limit: request.limit,
        )
        var summaries: [Conversation.ID: String] = [:]
        for digest in selected { summaries[digest.id] = ConversationToolsShared.summary(for: digest.id) }
        return Self.listResult(selected, summaries: summaries, currentID: currentID, timeZone: timeZone)
    }

    /// Stops between conversations, and every few dozen messages inside a long one, once `shouldStop` says the run is over.
    func search(_ arguments: [Any], shouldStop: () -> Bool) throws -> [String: Any] {
        let request = try Self.parseSearch(arguments)
        let outcome = ConversationSearch.search(
            ConversationToolsShared.loadDigests(), terms: request.terms, currentID: currentID,
            includeCurrent: request.includeCurrent, limit: request.limit, isCancelled: shouldStop,
            messages: { ConversationArchive.chatMessageTexts(in: $0, includesReasoning: false, hidesEmptyAndFailedReplies: true) },
        )
        return Self.searchResult(outcome, request: request, timeZone: timeZone)
    }

    func read(_ arguments: [Any]) throws -> [String: Any] {
        let request = try Self.parseRead(arguments)
        guard let conversation = sdb.conversationWith(identifier: request.conversationID) else { throw Self.notFoundError }
        let messages = ConversationArchive.chatMessageTexts(in: conversation.id, includesReasoning: request.includeReasoning, hidesEmptyAndFailedReplies: true)
        let attachments = sdb.attachmentNames(forMessages: messages.map(\.id))
        let digest = ConversationDigest(conversation: conversation, messages: messages)
        return Self.readResult(digest: digest, messages: messages, attachmentNames: attachments, request: request, timeZone: timeZone).value
    }

    // MARK: Arguments

    static func failure(_ message: String) -> NSError {
        NSError(domain: "FlowDownScript", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    static var notFoundError: NSError { failure("Conversation not found. It may have been deleted.") }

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
                throw ScriptConversationAPI.failure("The options of \(function) must be an object with any of: \(names).")
            }
            if let unknown = object.keys.sorted().first(where: { !allowed.contains($0) }) {
                throw ScriptConversationAPI.failure("\(function) has no option \"\(unknown)\". Use any of: \(names).")
            }
            values = object.filter { !($0.value is NSNull) }
        }

        func bool(_ key: String) throws -> Bool? {
            guard let value = values[key] else { return nil }
            guard let number = value as? NSNumber, number.isBool else { throw ScriptConversationAPI.failure("\(key) must be a boolean.") }
            return number.boolValue
        }

        func int(_ key: String, min: Int? = nil, error: String) throws -> Int? {
            guard let value = values[key] else { return nil }
            guard let number = ModelToolArguments.extractInt(value), min.map({ number >= $0 }) ?? true else { throw ScriptConversationAPI.failure(error) }
            return number
        }

        func string(_ key: String) throws -> String? {
            guard let value = values[key] else { return nil }
            guard let text = value as? String else { throw ScriptConversationAPI.failure("\(key) must be a string.") }
            return text.nilIfEmpty
        }

        func limit(default value: Int, range: ClosedRange<Int>) throws -> Int {
            let raw = try int("limit", error: "limit must be an integer.") ?? value
            return min(max(raw, range.lowerBound), range.upperBound)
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
            throw failure("searchConversations needs a query string, such as searchConversations('price').")
        }
        let options = try Options(arguments, at: 1, of: "searchConversations", allowing: ["limit", "includeCurrent"])
        return try SearchRequest(
            query: query, terms: ConversationSearch.terms(from: query),
            limit: options.limit(default: ConversationSearch.defaultLimit, range: ConversationSearch.limitRange),
            includeCurrent: options.bool("includeCurrent") ?? false,
        )
    }

    /// `FlowDown.readConversation(idOrLink, {mode, offset, maxLength, includeReasoning})`; an item from the list or search results works as the first argument too.
    static func parseRead(_ arguments: [Any]) throws -> ReadRequest {
        let target = arguments.first
        guard let raw = ((target as? String) ?? ((target as? [String: Any])?["id"] as? String))?.nilIfEmpty else {
            throw failure("readConversation needs a conversation id or link, such as readConversation(list[0].id).")
        }
        guard let conversationID = ConversationLink.conversationID(fromArgument: raw) else { throw notFoundError }
        let options = try Options(arguments, at: 1, of: "readConversation", allowing: ["mode", "offset", "maxLength", "includeReasoning"])
        var mode = ConversationReadMode.all
        if let rawMode = try options.string("mode") {
            let normalized = rawMode.lowercased() == "lastreply" ? ConversationReadMode.lastReply.rawValue : rawMode.lowercased()
            guard let parsed = ConversationReadMode(rawValue: normalized) else { throw failure("Invalid mode. Use \"last_reply\", \"all\", or \"paged\".") }
            mode = parsed
        }
        let offset = try options.int("offset", min: 0, error: "offset must be an integer 0 or greater.") ?? 0
        let range = ConversationReader.lengthRange
        let fallback = mode == .paged ? ConversationReader.defaultPagedLength : range.upperBound
        let maxLength = try options.int("maxLength", error: "maxLength must be an integer.")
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

    /// The text is cut to `maxLength` characters and `ConversationReader.maxBodyBytes`, so one result stays within 64 KB.
    static func readResult(
        digest: ConversationDigest, messages: [MessageTextRecord], attachmentNames: [Message.ID: [String]], request: ReadRequest, timeZone: TimeZone = .current,
    ) -> (value: [String: Any], slice: ConversationTextSlice) {
        let text: String
        var emptyNote: String?
        switch request.mode {
        case .lastReply:
            text = ConversationArchive.latestReply(in: messages, includesReasoning: request.includeReasoning) ?? ""
            if text.isEmpty { emptyNote = "This conversation has no assistant reply yet." }
        case .all, .paged:
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = timeZone
            formatter.dateFormat = "yyyy-MM-dd HH:mm"
            text = ConversationArchive.transcript(
                title: "", messages: messages,
                options: .init(includesReasoning: request.includeReasoning, attachmentNames: attachmentNames, dateFormatter: formatter),
            )
            if messages.isEmpty { emptyNote = "This conversation has no messages yet." }
        }
        let slice = ConversationReader.slice(text, offset: request.offset, maxCharacters: request.maxLength)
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
