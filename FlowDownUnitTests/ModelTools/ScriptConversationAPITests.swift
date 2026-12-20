@testable import FlowDown
import Foundation
import MarkdownView
import ScriptRuntime
import Storage
import Testing
import UIKit

private let referenceDate = Date(timeIntervalSince1970: 1_800_000_000)
private let utc = TimeZone(identifier: "UTC")!

private func digest(_ id: String, minutesAgo: Double, favorite: Bool = false, title: String? = nil) -> ConversationDigest {
    let lastActivity = referenceDate.addingTimeInterval(-minutesAgo * 60)
    return ConversationDigest(
        id: id, title: title ?? "Conversation \(id)", creation: lastActivity.addingTimeInterval(-3600),
        isFavorite: favorite, messageCount: 2, lastActivity: lastActivity,
    )
}

private func record(_ id: String, _ role: Message.Role, _ text: String, minute: Double = 0, in conversation: String = "c", reasoning: String = "") -> MessageTextRecord {
    MessageTextRecord(id: id, conversationId: conversation, role: role, creation: referenceDate.addingTimeInterval(minute * 60), document: text, reasoningContent: reasoning)
}

/// The UTF-8 size of a result as JSON, which is how a script that returns it hands it to the model.
private func jsonBytes(_ value: Any) throws -> Int {
    try JSONSerialization.data(withJSONObject: value).count
}

struct ScriptConversationAPITests {
    @Test
    func `recent conversations sort by activity and the first one besides the current is the neighbour`() throws {
        let digests = [digest("old", minutesAgo: 300), digest("current", minutesAgo: 1), digest("next", minutesAgo: 30), digest("fav", minutesAgo: 120, favorite: true)]
        let selected = ConversationRecents.select(digests, currentID: "current", includeCurrent: false, favoritesOnly: false, limit: 10)
        #expect(selected.map(\.id) == ["next", "fav", "old"])
        #expect(ConversationRecents.neighbour(of: "current", in: digests)?.id == "next")
        #expect(ConversationRecents.neighbour(of: nil, in: digests)?.id == "current")
        #expect(ConversationRecents.neighbour(of: "only", in: [digest("only", minutesAgo: 1)]) == nil)
        #expect(ConversationRecents.select(digests, currentID: "current", includeCurrent: true, favoritesOnly: false, limit: 2).map(\.id) == ["current", "next"])
        #expect(ConversationRecents.select(digests, currentID: "current", includeCurrent: false, favoritesOnly: true, limit: 10).map(\.id) == ["fav"])

        let tied = [digest("b", minutesAgo: 5), digest("a", minutesAgo: 5)]
        #expect(ConversationToolsShared.sortedByActivity(tied).map(\.id) == ["a", "b"])

        let request = try ScriptConversationAPI.parseList([])
        #expect(request == .init(limit: 10, includeCurrent: false, favoritesOnly: false))
        #expect(try ScriptConversationAPI.parseList([NSNull()]) == request)
        #expect(try ScriptConversationAPI.parseList([["limit": 500]]).limit == ConversationRecents.limitRange.upperBound)
        #expect(try ScriptConversationAPI.parseList([["limit": 0, "includeCurrent": true, "favoritesOnly": NSNull()]]) == .init(limit: 1, includeCurrent: true, favoritesOnly: false))
        for bad: [Any] in [[["includeCurrent": "maybe"]], [["include_current": true]], [["limit": 2.5]], [["limit": true]], [5], ["recent"]] {
            #expect(throws: (any Error).self, "\(bad)") { try ScriptConversationAPI.parseList(bad) }
        }

        let items = ScriptConversationAPI.listResult(selected, summaries: ["next": "Pricing"], currentID: "current", timeZone: utc)
        #expect(items.map { $0["id"] as? String } == ["next", "fav", "old"])
        let next = try #require(items.first)
        #expect(next["title"] as? String == "Conversation next" && next["summary"] as? String == "Pricing")
        #expect(next["link"] as? String == "[Conversation next](flowdown://conversation/next)" && next["url"] as? String == "flowdown://conversation/next")
        #expect(next["lastActive"] as? String == "2027-01-15 07:30" && next["messageCount"] as? Int == 2 && next["favorite"] as? Bool == false)
        #expect(next["current"] == nil && items[1]["favorite"] as? Bool == true && items[1]["summary"] == nil)
        let withCurrent = ScriptConversationAPI.listResult(
            ConversationRecents.select(digests, currentID: "current", includeCurrent: true, favoritesOnly: false, limit: 10), summaries: [:], currentID: "current",
        )
        #expect(withCurrent.first?["id"] as? String == "current" && withCurrent.first?["current"] as? Bool == true && withCurrent.dropFirst().allSatisfy { $0["current"] == nil })
        #expect(ScriptConversationAPI.listResult([], summaries: [:], currentID: nil).isEmpty)
    }

    @Test
    func `search matches all keywords, keeps context around the hit, and caps hits per conversation`() throws {
        #expect(ConversationSearch.terms(from: "  price  Price 39 ") == ["price", "39"])
        #expect(ConversationSearch.terms(from: (1 ... 20).map(String.init).joined(separator: " ")).count == ConversationSearch.maxTerms)
        #expect(ConversationSearch.matches("Café ＡＢＣ", terms: ["cafe", "abc"]))
        #expect(!ConversationSearch.matches("Price only", terms: ["price", "month"]))
        #expect(!ConversationSearch.matches("anything", terms: []))

        let long = String(repeating: "a", count: 200) + " 每月 39 元 " + String(repeating: "b", count: 200)
        let snippet = try #require(ConversationSearch.snippet(in: long, terms: ["39"]))
        #expect(snippet.hasPrefix("…") && snippet.hasSuffix("…") && snippet.contains("每月 39 元"))
        #expect(snippet.count <= ConversationSearch.contextLength * 2 + "39".count + 2)
        #expect(ConversationSearch.snippet(in: "Price is\n\n39   per month", terms: ["PRICE", "month"]) == "Price is 39 per month")

        let messages = (0 ..< 5).map { record("m\($0)", $0 % 2 == 0 ? .user : .assistant, "price \($0)", minute: Double($0)) }
        let found = ConversationSearch.hits(in: messages, terms: ["price"])
        #expect(found.total == 5 && found.hits.map(\.messageID) == ["m2", "m3", "m4"])
        #expect(found.hits.count == ConversationSearch.maxHitsPerConversation)
    }

    @Test
    func `search stops at the limit, the deadline, or cancellation and links every hit to its message`() throws {
        let digests = (0 ..< 6).map { digest("c\($0)", minutesAgo: Double($0 + 1)) } + [digest("current", minutesAgo: 0)]
        let messages: (Conversation.ID) -> [MessageTextRecord] = { [record("\($0)-m", .user, "price for \($0)", in: $0)] }

        let limited = ConversationSearch.search(digests, terms: ["price"], currentID: "current", includeCurrent: false, limit: 2, messages: messages)
        #expect(limited.matches.map(\.digest.id) == ["c0", "c1"] && limited.scannedConversations == 2 && limited.totalConversations == 6 && !limited.stoppedEarly)

        let withCurrent = ConversationSearch.search(digests, terms: ["price"], currentID: "current", includeCurrent: true, limit: 1, messages: messages)
        #expect(withCurrent.matches.map(\.digest.id) == ["current"])

        let titleOnly = ConversationSearch.search([digest("t", minutesAgo: 1, title: "Price talk")], terms: ["price"], currentID: nil, includeCurrent: false, limit: 5, messages: { _ in [] })
        #expect(titleOnly.matches.first?.titleMatched == true && titleOnly.matches.first?.hits.isEmpty == true)

        var ticks = 0.0
        let late = ConversationSearch.search(
            digests, terms: ["price"], currentID: nil, includeCurrent: true, limit: 20,
            deadline: Date(timeIntervalSince1970: 3), now: {
                ticks += 1
                return Date(timeIntervalSince1970: ticks)
            }, messages: messages,
        )
        #expect(late.stoppedEarly && late.scannedConversations == 2 && late.matches.count == 2)

        let cancelled = ConversationSearch.search(digests, terms: ["price"], currentID: nil, includeCurrent: true, limit: 20, isCancelled: { true }, messages: messages)
        #expect(cancelled.stoppedEarly && cancelled.scannedConversations == 0 && cancelled.matches.isEmpty)

        // A huge conversation is cut short too, keeping its newest hits.
        let huge = (0 ..< 200).map { record("h\($0)", .user, "price \($0)", minute: Double($0), in: "c0") }
        let partial = ConversationSearch.hits(in: huge, terms: ["price"]) { true }
        #expect(!partial.complete && partial.total == ConversationSearch.stopCheckInterval && partial.hits.map(\.messageID) == ["h197", "h198", "h199"])
        #expect(ConversationSearch.hits(in: huge, terms: ["price"]).complete)
        var clock = 0.0
        let cutShort = ConversationSearch.search(
            digests, terms: ["price"], currentID: "current", includeCurrent: false, limit: 20,
            deadline: Date(timeIntervalSince1970: 2), now: {
                clock += 1
                return Date(timeIntervalSince1970: clock)
            }, messages: { $0 == "c0" ? huge : messages($0) },
        )
        #expect(cutShort.stoppedEarly && cutShort.scannedConversations == 1 && cutShort.matches.first?.matchingMessages == ConversationSearch.stopCheckInterval)

        let request = try ScriptConversationAPI.parseSearch(["price"])
        #expect(request == .init(query: "price", terms: ["price"], limit: ConversationSearch.defaultLimit, includeCurrent: false))
        #expect(try ScriptConversationAPI.parseSearch(["price 39", ["limit": 99, "includeCurrent": true]]) == .init(query: "price 39", terms: ["price", "39"], limit: 20, includeCurrent: true))
        for bad: [Any] in [[], [""], [NSNull()], [39], ["price", ["query": "x"]], ["price", "limit"]] {
            #expect(throws: (any Error).self, "\(bad)") { try ScriptConversationAPI.parseSearch(bad) }
        }

        let result = ScriptConversationAPI.searchResult(limited, request: request, timeZone: utc)
        let matches = try #require(result["matches"] as? [[String: Any]])
        #expect(matches.map { $0["id"] as? String } == ["c0", "c1"] && result["stoppedEarly"] as? Bool == false)
        #expect(result["searchedConversations"] as? Int == 2 && result["totalConversations"] as? Int == 6)
        #expect(matches[0]["link"] as? String == "[Conversation c0](flowdown://conversation/c0)" && matches[0]["matchingMessages"] as? Int == 1)
        let hit = try #require((matches[0]["hits"] as? [[String: Any]])?.first)
        #expect(hit["link"] as? String == "[Conversation c0](flowdown://conversation/c0?message=c0-m)" && hit["url"] as? String == "flowdown://conversation/c0?message=c0-m")
        #expect(hit["role"] as? String == "user" && hit["time"] as? String == "2027-01-15 08:00" && hit["snippet"] as? String == "price for c0" && hit["messageId"] as? String == "c0-m")
        #expect(result["note"] as? String == "Searched 2 of 6 conversations, not counting the current conversation.")
        let twoAtMost = ScriptConversationAPI.SearchRequest(query: "price", terms: ["price"], limit: 2, includeCurrent: false)
        #expect(ScriptConversationAPI.searchNote(limited, request: twoAtMost).hasSuffix("Older conversations may match too; raise limit to see them."))
        let stopped = ScriptConversationAPI.searchResult(cancelled, request: request)
        #expect(stopped["stoppedEarly"] as? Bool == true && (stopped["note"] as? String)?.contains("stopped early") == true)
        let titleResult = ScriptConversationAPI.searchResult(titleOnly, request: request)
        #expect(((titleResult["matches"] as? [[String: Any]])?.first?["titleMatches"] as? Bool) == true)
    }

    @Test
    func `read pages by character offset and keeps every result within 64 KB`() throws {
        let first = ConversationReader.slice("abcdefghij", offset: 0, maxCharacters: 4)
        #expect(first.text == "abcd" && first.nextOffset == 4)
        #expect(ConversationReader.pagingNote(for: first, mode: .paged)?.contains("FlowDown.readConversation again with {mode: \"paged\", offset: 4}") == true)
        #expect(ConversationReader.pagingNote(for: first, mode: .lastReply)?.contains("{mode: \"last_reply\", offset: 4}") == true)
        let last = ConversationReader.slice("abcdefghij", offset: 8, maxCharacters: 4)
        #expect(last.text == "ij" && last.nextOffset == nil)
        let past = ConversationReader.slice("abcdefghij", offset: 50, maxCharacters: 4)
        #expect(past.text.isEmpty && past.startOffset == 10)
        #expect(ConversationReader.pagingNote(for: past, mode: .paged)?.contains("past the end") == true)

        let wide = String(repeating: "价", count: 100)
        let capped = ConversationReader.slice(wide, offset: 0, maxCharacters: 100, maxBytes: 30)
        #expect(capped.text.count == 10 && capped.nextOffset == 10)

        let text = String(repeating: "价格abc😀", count: 30000)
        var offset = 0
        var collected = ""
        while true {
            let page = ConversationReader.slice(text, offset: offset, maxCharacters: 60000)
            #expect(page.text.utf8.count <= ConversationReader.maxBodyBytes)
            collected += page.text
            guard let next = page.nextOffset else { break }
            offset = next
        }
        #expect(collected == text)

        let big = digest("big", minutesAgo: 1)
        let messages = (0 ..< 40).map {
            record("b\($0)", $0 % 2 == 0 ? .user : .assistant, String(repeating: "价格每月三十九元", count: 400), minute: Double($0), in: "big", reasoning: "SECRET-REASONING")
        }
        let arguments: [[Any]] = [
            ["big"],
            [["id": "big", "title": "Conversation big"]],
            ["big", ["mode": "paged", "maxLength": 60000, "includeReasoning": true]],
            ["[Conversation big](flowdown://conversation/big)", ["mode": "all", "offset": 1000]],
            ["<flowdown://conversation/big>", ["mode": "last_reply"]],
            ["big", ["mode": "lastReply"]],
        ]
        for argument in arguments {
            let request = try ScriptConversationAPI.parseRead(argument)
            #expect(request.conversationID == "big")
            let read = try ScriptConversationAPI.readResult(digest: big, messages: messages, attachmentNames: [:], request: request, timeZone: utc)
            #expect(try jsonBytes(read.value) <= ConversationReader.maxOutputBytes, "\(argument)")
            #expect((read.value["text"] as? String)?.utf8.count ?? .max <= ConversationReader.maxBodyBytes)
            #expect(read.value["link"] as? String == "[Conversation big](flowdown://conversation/big)" && read.value["mode"] as? String == request.mode.rawValue)
            if request.mode == .lastReply {
                #expect(read.value["text"] as? String == messages.last?.document && read.value["nextOffset"] is NSNull)
            } else {
                #expect(read.slice.nextOffset != nil && read.value["nextOffset"] as? Int == read.slice.nextOffset && (read.value["note"] as? String)?.contains("offset: \(read.slice.endOffset)}") == true)
            }
        }

        let small = [
            record("s1", .user, "What is the price?", minute: 0, in: "small"),
            record("s2", .assistant, "每月 39 元", minute: 1, in: "small", reasoning: "SECRET-REASONING"),
        ]
        let smallDigest = digest("small", minutesAgo: 1)
        let all = try ScriptConversationAPI.parseRead(["small"])
        #expect(all == .init(conversationID: "small", mode: .all, offset: 0, maxLength: ConversationReader.lengthRange.upperBound, includeReasoning: false))
        let transcript = try ScriptConversationAPI.readResult(digest: smallDigest, messages: small, attachmentNames: ["s1": ["invoice.pdf"]], request: all, timeZone: utc)
        let smallText = try #require(transcript.value["text"] as? String)
        #expect(smallText.contains("每月 39 元") && smallText.contains("invoice.pdf") && !smallText.contains("SECRET-REASONING"))
        #expect(transcript.slice.nextOffset == nil && transcript.value["nextOffset"] is NSNull && transcript.value["note"] == nil)
        #expect(transcript.value["totalLength"] as? Int == smallText.count && transcript.value["offset"] as? Int == 0 && transcript.value["endOffset"] as? Int == smallText.count)
        let reasoning = try ScriptConversationAPI.parseRead(["small", ["includeReasoning": true]])
        #expect((try ScriptConversationAPI.readResult(digest: smallDigest, messages: small, attachmentNames: [:], request: reasoning).value["text"] as? String)?.contains("SECRET-REASONING") == true)
        let reply = try ScriptConversationAPI.parseRead(["small", ["mode": "LAST_REPLY"]])
        let replyText = try #require(try ScriptConversationAPI.readResult(digest: smallDigest, messages: small, attachmentNames: [:], request: reply).value["text"] as? String)
        #expect(reply.mode == .lastReply && replyText == "每月 39 元")
        let noReply = try ScriptConversationAPI.readResult(digest: smallDigest, messages: Array(small.prefix(1)), attachmentNames: [:], request: reply).value
        #expect(noReply["text"] as? String == "" && noReply["note"] as? String == "This conversation has no assistant reply yet.")
        let empty = try ScriptConversationAPI.readResult(digest: smallDigest, messages: [], attachmentNames: [:], request: all).value
        #expect(empty["note"] as? String == "This conversation has no messages yet.")

        for bad: [Any] in [[], [""], [NSNull()], [42], [["title": "no id"]], ["x", ["mode": "everything"]], ["x", ["offset": -1]], ["x", ["conversation_id": "x"]], ["x", ["includeReasoning": "yes"]]] {
            #expect(throws: (any Error).self, "\(bad)") { try ScriptConversationAPI.parseRead(bad) }
        }
        #expect(throws: (any Error).self) { try ScriptConversationAPI.parseRead(["flowdown://new/x"]) }
        #expect(try ScriptConversationAPI.parseRead(["x", ["mode": "paged"]]).maxLength == ConversationReader.defaultPagedLength)
        #expect(try ScriptConversationAPI.parseRead(["x", ["maxLength": 5]]).maxLength == ConversationReader.lengthRange.lowerBound)
        #expect(try ScriptConversationAPI.parseRead(["x", ["maxLength": 999_999]]).maxLength == ConversationReader.lengthRange.upperBound)
    }

    @Test
    func `whole numbers beyond Int never trap and land on the nearest allowed value`() throws {
        let huge = 9_223_372_036_854_775_808.0 // 2^63
        #expect(ModelToolArguments.extractInt(huge) == nil && ModelToolArguments.extractInt(NSNumber(value: huge)) == nil && ModelToolArguments.extractInt(-huge * 2) == nil)
        #expect(ModelToolArguments.extractInt(-huge) == Int.min && ModelToolArguments.extractInt(NSNumber(value: 42.0)) == 42 && ModelToolArguments.extractInt(2.5) == nil)
        #expect(ModelToolArguments.extractSaturatingInt(huge) == .max && ModelToolArguments.extractSaturatingInt(NSNumber(value: huge)) == .max && ModelToolArguments.extractSaturatingInt(-huge * 2) == .min)
        for bad: Any in [Double.infinity, Double.nan, 2.5, true, "5"] {
            #expect(ModelToolArguments.extractSaturatingInt(bad) == nil, "\(bad)")
        }

        #expect(try ScriptConversationAPI.parseList([["limit": huge]]).limit == ConversationRecents.limitRange.upperBound)
        #expect(try ScriptConversationAPI.parseList([["limit": -huge * 2]]).limit == ConversationRecents.limitRange.lowerBound)
        #expect(try ScriptConversationAPI.parseSearch(["price", ["limit": huge]]).limit == ConversationSearch.limitRange.upperBound)
        let far = try ScriptConversationAPI.parseRead(["x", ["mode": "paged", "offset": huge, "maxLength": huge]])
        #expect(far.offset == .max && far.maxLength == ConversationReader.lengthRange.upperBound)
        #expect(try ScriptConversationAPI.parseRead(["x", ["maxLength": -huge]]).maxLength == ConversationReader.lengthRange.lowerBound)
        #expect(throws: (any Error).self) { try ScriptConversationAPI.parseRead(["x", ["offset": -huge]]) }

        let messages = [record("m1", .user, "hello", in: "x"), record("m2", .assistant, "hi", minute: 1, in: "x")]
        for mode in ConversationReadMode.allCases {
            let request = ScriptConversationAPI.ReadRequest(conversationID: "x", mode: mode, offset: far.offset, maxLength: far.maxLength, includeReasoning: false)
            let past = try ScriptConversationAPI.readResult(digest: digest("x", minutesAgo: 1), messages: messages, attachmentNames: [:], request: request, timeZone: utc)
            #expect(past.value["text"] as? String == "" && past.value["nextOffset"] is NSNull && (past.value["note"] as? String)?.contains("past the end") == true, "\(mode)")
        }
    }

    @Test
    func `a read accepts a list item or a search hit and builds only the window it returns`() throws {
        let hit: [String: Any] = ["messageId": "M1", "role": "user", "snippet": "price", "link": "[Conversation p](flowdown://conversation/p?message=M1)", "url": "flowdown://conversation/p?message=M1"]
        #expect(try ScriptConversationAPI.parseRead([hit]).conversationID == "p")
        #expect(try ScriptConversationAPI.parseRead([["link": "[Conversation p](flowdown://conversation/p)"]]).conversationID == "p")
        #expect(try ScriptConversationAPI.parseRead([["conversationId": "p", "url": "flowdown://conversation/other"]]).conversationID == "p")
        #expect(try ScriptConversationAPI.parseRead([["id": "p", "url": "flowdown://conversation/other"]]).conversationID == "p")

        // Line breaks, quotes, a combining accent and a message ending in a carriage return that joins the following line break.
        let messages = (0 ..< 30).map { index in
            let body = "line \(index) " + String(repeating: "价格 \"q\" \\ ", count: index * 9) + (index == 5 ? "e\u{301}" : "") + (index == 3 ? "\r" : "")
            return record("p\(index)", index % 2 == 0 ? .user : .assistant, body, minute: Double(index), in: "p", reasoning: "thinking \(index)")
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = utc
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        let pageDigest = digest("p", minutesAgo: 1)
        for includeReasoning in [false, true] {
            let options = ConversationArchive.TranscriptOptions(includesReasoning: includeReasoning, attachmentNames: ["p4": ["a.pdf"]], dateFormatter: formatter)
            let full = ConversationArchive.transcript(title: "", messages: messages, options: options)
            #expect(full.count > 8000)
            for offset in [0, 1, 37, 2500, 4000, full.count - 3, full.count, full.count + 10] {
                for length in [1000, 4000] {
                    let request = ScriptConversationAPI.ReadRequest(conversationID: "p", mode: .paged, offset: offset, maxLength: length, includeReasoning: includeReasoning)
                    let page = try ScriptConversationAPI.readResult(digest: pageDigest, messages: messages, attachmentNames: ["p4": ["a.pdf"]], request: request, timeZone: utc)
                    #expect(page.slice == ConversationReader.slice(full, offset: offset, maxCharacters: length), "\(offset) \(length) \(includeReasoning)")
                }
            }
        }

        // A run that is over stops the read between messages.
        var checks = 0
        let request = ScriptConversationAPI.ReadRequest(conversationID: "p", mode: .all, offset: 0, maxLength: 60000, includeReasoning: false)
        #expect(throws: (any Error).self) {
            try ScriptConversationAPI.readResult(digest: pageDigest, messages: messages, attachmentNames: [:], request: request, timeZone: utc) {
                checks += 1
                return checks > 3
            }
        }
        #expect(checks == 4)
        let api = ScriptConversationAPI(currentID: nil, digests: { [digest("a", minutesAgo: 1), digest("b", minutesAgo: 2)] })
        #expect(throws: (any Error).self) { try api.list([]) { true } }
    }

    @Test
    func `a search slower than the run's time limit hands back what it found before the run is stopped`() async throws {
        let digests = (0 ..< 10).map { digest("s\($0)", minutesAgo: Double($0 + 1)) }
        let slow: @Sendable (Conversation.ID) -> [MessageTextRecord] = { id in
            Thread.sleep(forTimeInterval: 0.4)
            return [record("\(id)-m", .user, "price for \(id)", in: id)]
        }
        #expect(ScriptConversationAPI.searchDeadline(timeRemaining: 30, now: referenceDate) == referenceDate.addingTimeInterval(ConversationSearch.timeBudget))
        #expect(ScriptConversationAPI.searchDeadline(timeRemaining: 10, now: referenceDate) == referenceDate.addingTimeInterval(9))
        #expect(ScriptConversationAPI.searchDeadline(timeRemaining: 1, now: referenceDate) == referenceDate.addingTimeInterval(0.5))
        #expect(ScriptConversationAPI.searchDeadline(timeRemaining: 0, now: referenceDate) == referenceDate)

        let api = ScriptConversationAPI(currentID: nil, timeZone: utc, digests: { digests }, searchMessages: slow)
        let script = "var r = FlowDown.searchConversations('price', {limit: 20}); JSON.stringify({stoppedEarly: r.stoppedEarly, matches: r.matches.length, note: r.note})"
        let clock = ContinuousClock()
        let started = clock.now
        let outcome = await MTFlowDownScriptTool.run(.init(script: script, timeout: 2), globals: [ScriptConversationAPI.globalName: api.functions])
        #expect(outcome.status == .succeeded && clock.now - started < .seconds(2), "\(outcome.status.rawValue) \(outcome.text)")
        let result = try #require(try JSONSerialization.jsonObject(with: Data(outcome.text.utf8)) as? [String: Any])
        let found = try #require(result["matches"] as? Int)
        #expect(result["stoppedEarly"] as? Bool == true && found > 0 && found < digests.count, "\(result)")
        #expect((result["note"] as? String)?.contains("stopped early") == true && api.returnedConversations)
        #expect(try MTFlowDownScriptTool.output(for: outcome, timeout: 2, citesConversations: api.returnedConversations).text.hasPrefix(ConversationToolsShared.linkInstruction))

        // Cancelling still stops a search at once.
        let cancelledAPI = ScriptConversationAPI(currentID: nil, timeZone: utc, digests: { digests }, searchMessages: slow)
        let runner = ScriptRunner(source: "FlowDown.searchConversations('price', {limit: 20})", timeout: 30, globals: [ScriptConversationAPI.globalName: cancelledAPI.functions])
        let cancelStarted = clock.now
        async let cancelled = withCheckedContinuation { continuation in runner.start { continuation.resume(returning: $0) } }
        try await Task.sleep(for: .milliseconds(500))
        runner.cancel()
        #expect(await cancelled.status == .cancelled && clock.now - cancelStarted < .seconds(2))
    }

    @Test
    func `conversation links round trip with and without a message`() throws {
        let plain = try #require(ConversationLink.url(for: "ABC-123"))
        #expect(plain.absoluteString == "flowdown://conversation/ABC-123")
        #expect(ConversationLink.target(from: plain) == .init(conversationID: "ABC-123"))
        let deep = try #require(ConversationLink.url(for: "ABC-123", messageID: "MSG-9"))
        #expect(deep.absoluteString == "flowdown://conversation/ABC-123?message=MSG-9")
        #expect(ConversationLink.target(from: deep) == .init(conversationID: "ABC-123", messageID: "MSG-9"))
        #expect(ConversationLink.url(for: "ABC", messageID: " ")?.absoluteString == "flowdown://conversation/ABC")
        #expect(ConversationLink.url(for: "") == nil)

        for raw in ["flowdown://conversation/", "flowdown://conversation/a/b", "flowdown://new/hello", "https://conversation/abc", "flowdown://models/exchange"] {
            let url = try #require(URL(string: raw))
            #expect(ConversationLink.target(from: url) == nil, "\(raw)")
        }
        let emptyMessage = try #require(URL(string: "flowdown://conversation/ABC?message="))
        #expect(ConversationLink.target(from: emptyMessage) == .init(conversationID: "ABC"))
        #expect(ConversationLink.conversationID(fromArgument: " <flowdown://conversation/XYZ?message=1> ") == "XYZ")
        #expect(ConversationLink.conversationID(fromArgument: "XYZ") == "XYZ" && ConversationLink.conversationID(fromArgument: "  ") == nil)
        for pasted in [
            "[Pricing](flowdown://conversation/XYZ)",
            "flowdown://conversation/XYZ)",
            "see [Pricing \\[v2\\]](flowdown://conversation/XYZ?message=M1).",
            "FlowDown://Conversation/XYZ",
            "`flowdown://conversation/XYZ`",
        ] {
            #expect(ConversationLink.conversationID(fromArgument: pasted) == "XYZ", "\(pasted)")
        }
        #expect(ConversationLink.conversationID(fromArgument: "flowdown://new/XYZ") == nil)
        #expect(ConversationLink.conversationID(fromArgument: "[x](flowdown://conversation/)") == nil)
        #expect(ConversationLink.markdown(title: "Price [draft]\nv2", conversationID: "X", messageID: "M") == #"[Price \[draft\] v2](flowdown://conversation/X?message=M)"#)
        #expect(ConversationLink.markdown(title: "", conversationID: "X") == "[\(String(localized: "Untitled"))](flowdown://conversation/X)")
    }

    @Test
    @MainActor
    func `in-app flowdown links only open conversations while external new links keep sending`() throws {
        let newURL = try ShortcutUtilities.newConversationURL(initialMessage: "Hello there")
        #expect(FlowDownURLRouting.action(for: newURL, source: .external) == .newConversation(text: "Hello there", sendsImmediately: true))
        #expect(FlowDownURLRouting.action(for: newURL, source: .inApp) == .refused)
        let emptyURL = try ShortcutUtilities.newConversationURL(initialMessage: nil)
        #expect(FlowDownURLRouting.action(for: emptyURL, source: .external) == .newConversation(text: "", sendsImmediately: false))
        #expect(FlowDownURLRouting.action(for: emptyURL, source: .inApp) == .refused)

        let link = try #require(ConversationLink.url(for: "C1", messageID: "M1"))
        for source in [FlowDownURLSource.external, .inApp] {
            #expect(FlowDownURLRouting.action(for: link, source: source) == .openConversation(.init(conversationID: "C1", messageID: "M1")))
            for raw in ["flowdown://models/exchange?stage=handshake", "flowdown://new", "https://example.com/new/hello", "flowdown://open/C1", "flowdown://conversation/"] {
                let url = try #require(URL(string: raw))
                let expected: FlowDownURLAction? = source == .inApp && url.scheme == "flowdown" ? .refused : nil
                #expect(FlowDownURLRouting.action(for: url, source: source) == expected, "\(raw)")
            }
        }
    }

    @Test
    @MainActor
    func `markdown views share link handling and links the app opens itself stay in-app`() throws {
        let quoted = MarkdownLinkTapHandler.resolve(.string(" \u{201C}flowdown://conversation/ABC\u{201D} "))
        #expect(quoted.url.flatMap(ConversationLink.target(from:)) == .init(conversationID: "ABC"))
        let web = try #require(URL(string: "HTTPS://example.com"))
        #expect(MarkdownLinkTapHandler.resolve(.url(web)).url == web && web.isWebLink)
        let newLink = try #require(URL(string: "flowdown://new/hi"))
        #expect(!newLink.isWebLink && !URL(fileURLWithPath: "/tmp/a").isWebLink)

        let controller = PreviousVersionsController(versions: [AssistantReplyVersion(document: "[Pricing](flowdown://conversation/ABC)")], theme: MarkdownTheme()) { _ in }
        controller.loadViewIfNeeded()
        func markdownViews(in view: UIView) -> [MarkdownTextView] {
            var found = view.subviews.flatMap { markdownViews(in: $0) }
            if let markdown = view as? MarkdownTextView { found.append(markdown) }
            return found
        }
        let versionViews = markdownViews(in: controller.view)
        #expect(!versionViews.isEmpty && versionViews.allSatisfy { $0.linkHandler != nil })

        #expect(FlowDownURLSource(sourceApplication: "wiki.qaq.flow", ownBundleIdentifier: "wiki.qaq.flow") == .inApp)
        #expect(FlowDownURLSource(sourceApplication: "com.apple.mobilesafari", ownBundleIdentifier: "wiki.qaq.flow") == .external)
        #expect(FlowDownURLSource(sourceApplication: nil, ownBundleIdentifier: "wiki.qaq.flow") == .external)
        #expect(FlowDownURLSource(sourceApplication: nil, ownBundleIdentifier: nil) == .external)
    }

    @Test
    func `a pending message focus survives only until another conversation is shown`() {
        let pending = FlowDownLinkRouter.PendingFocus(conversationID: "A", messageID: "m1")
        let shown = FlowDownLinkRouter.resolve(pending, shown: "A", latestSelection: "A")
        #expect(shown.message == "m1" && shown.remaining == nil)
        let inFlight = FlowDownLinkRouter.resolve(pending, shown: "B", latestSelection: "A")
        #expect(inFlight.message == nil && inFlight.remaining == pending)
        let replaced = FlowDownLinkRouter.resolve(pending, shown: "B", latestSelection: "B")
        #expect(replaced.message == nil && replaced.remaining == nil)
        #expect(FlowDownLinkRouter.resolve(nil, shown: "A", latestSelection: "A").message == nil)
    }

    @Test
    @MainActor
    func `message links land on the message row or the nearest earlier row`() {
        let rows = ["Hint.date.2027-01-15", "UserContent.u1", "Activity.a1", "AiContent.a1", "UserContent.u2", "Activity.t1"]
        let order = ["u1", "a1", "x1", "u2", "t1", "t2"]
        #expect(MessageListView.entryIndex(showing: "u1", entryIDs: rows, messageOrder: order) == 1)
        #expect(MessageListView.entryIndex(showing: "a1", entryIDs: rows, messageOrder: order) == 3)
        #expect(MessageListView.entryIndex(showing: "x1", entryIDs: rows, messageOrder: order) == 3)
        #expect(MessageListView.entryIndex(showing: "t2", entryIDs: rows, messageOrder: order) == 5)
        #expect(MessageListView.entryIndex(showing: "gone", entryIDs: rows, messageOrder: order) == nil)
        #expect(MessageListView.entryIndex(showing: "u1", entryIDs: [], messageOrder: order) == nil)
    }
}

@Suite(.serialized)
struct ScriptConversationAPIStorageTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    @MainActor
    private func openDataAreaSession(title: String) async throws -> (Conversation, ConversationSession, FDConvStore) {
        let conv = FlowDownTestContext.makeConversation(title: title)
        let session = ConversationSessionManager.shared.session(for: conv.id)
        await session.waitUntilOpen()
        let store = try #require(session.engine?.store)
        return (conv, session, store)
    }

    @Test
    @MainActor
    func `the API reads only chat text and never sees deleted conversations`() async throws {
        let unique = UUID().uuidString
        let start = Date().addingTimeInterval(-600)
        let (kept, keptSession, keptStore) = try await openDataAreaSession(title: "Kept \(unique)")
        let (deleted, deletedSession, deletedStore) = try await openDataAreaSession(title: "Deleted \(unique)")
        defer { ConversationManager.shared.deleteConversation(identifier: kept.id) }

        let u1Id = FDConvStore.newId()
        let a1Id = FDConvStore.newId()
        let t1Id = FDConvStore.newId()
        let removedId = FDConvStore.newId()
        let startMs = ConversationTimestamp.milliseconds(of: start)
        try keptStore.append([
            FDConvStore.Record(id: u1Id, parentId: keptStore.tree.activeLeafId, body: .message(.user(PIUserMessage(content: .text("price \(unique) is 39 per month"), timestamp: startMs)))),
            FDConvStore.Record(id: a1Id, parentId: u1Id, body: .message(.assistant(PIAssistantMessage(content: [.thinking(.init(thinking: "hidden reasoning \(unique)")), .text(.init(text: "Agreed on 39 \(unique)"))], api: "", provider: "", model: "", stopReason: "stop", timestamp: startMs + 60_000)))),
            FDConvStore.Record(id: t1Id, parentId: a1Id, body: .message(.toolResult(PIToolResultMessage(toolCallId: "tc-1", toolName: "tool", content: [.text(.init(text: "tool output \(unique)"))], details: nil, isError: false, timestamp: startMs + 120_000)))),
            FDConvStore.Record(id: removedId, parentId: t1Id, body: .message(.user(PIUserMessage(content: .text("price \(unique) was 59 before"), timestamp: startMs + 180_000)))),
        ])
        try keptStore.erase([removedId])
        keptSession.refreshContentsFromDatabase()
        try deletedStore.append([
            FDConvStore.Record(id: FDConvStore.newId(), parentId: deletedStore.tree.activeLeafId, body: .message(.user(PIUserMessage(content: .text("price \(unique) is 99 per month"), timestamp: startMs)))),
        ])
        deletedSession.refreshContentsFromDatabase()
        ConversationManager.shared.deleteConversation(identifier: deleted.id)
        await FlowDownTestContext.flushConversation(kept.id)

        let texts = ConversationArchive.chatMessageTexts(in: kept.id)
        #expect(texts.map(\.role) == [.user, .assistant] && texts.last?.reasoningContent == "hidden reasoning \(unique)")
        #expect(ConversationArchive.chatMessageTexts(in: kept.id, includesReasoning: false).map(\.reasoningContent) == ["", ""])
        let digests = ConversationToolsShared.loadDigests()
        #expect(digests.contains { $0.id == kept.id && $0.messageCount == 2 } && !digests.contains { $0.id == deleted.id })

        let api = ScriptConversationAPI(currentID: nil)
        let search = try api.search(["price \(unique)", ["limit": 20]]) { false }
        let matches = try #require(search["matches"] as? [[String: Any]])
        #expect(matches.map { $0["id"] as? String } == [kept.id] && matches.first?["title"] as? String == "Kept \(unique)")
        let hits = try #require(matches.first?["hits"] as? [[String: Any]])
        #expect(hits.map { $0["url"] as? String } == ["flowdown://conversation/\(kept.id)?message=\(texts[0].id)"])
        #expect((hits.first?["snippet"] as? String)?.contains("is 39 per month") == true)

        let read = try api.read([kept.id])
        let text = try #require(read["text"] as? String)
        #expect(text.contains("Agreed on 39 \(unique)") && !text.contains("hidden reasoning") && !text.contains("tool output") && read["messageCount"] as? Int == 2)
        #expect(throws: (any Error).self) { try api.read([deleted.id]) }

        let list = try api.list([["limit": 50, "includeCurrent": true]])
        #expect(list.contains { $0["id"] as? String == kept.id } && !list.contains { $0["id"] as? String == deleted.id })
        #expect(api.returnedConversations == false, "only calls made through the script functions count")
    }

    @Test
    @MainActor
    func `the API leaves out tool-only turns and failed replies, counts only what it shows, and Shortcuts keep the full transcript`() async throws {
        let unique = UUID().uuidString
        let start = Date(timeIntervalSince1970: (Date().timeIntervalSince1970 / 60).rounded(.down) * 60 - 3600)
        let placeholder = String(localized: "Thinking finished without output any content.")
        let failure = "Provider returned 503 from https://api.example.com/v1/chat \(unique)-FAILED"
        let (conversation, session, store) = try await openDataAreaSession(title: "Noise \(unique)")
        defer { ConversationManager.shared.deleteConversation(identifier: conversation.id) }

        func ts(_ minute: Double) -> Int64 {
            ConversationTimestamp.milliseconds(of: start.addingTimeInterval(minute * 60))
        }
        let ids = (0 ..< 9).map { _ in FDConvStore.newId() }
        let parent0 = store.tree.activeLeafId
        try store.append([
            FDConvStore.Record(id: ids[0], parentId: parent0, body: .message(.user(PIUserMessage(content: .text("What is the price \(unique)?"), timestamp: ts(0))))),
            FDConvStore.Record(id: ids[1], parentId: ids[0], body: .message(.assistant(PIAssistantMessage(content: [.text(.init(text: " "))], api: "", provider: "", model: "", stopReason: "stop", timestamp: ts(1))))),
            FDConvStore.Record(id: ids[2], parentId: ids[1], body: .message(.toolResult(PIToolResultMessage(toolCallId: "tc-noise", toolName: "tool", content: [.text(.init(text: "tool output \(unique)"))], details: nil, isError: false, timestamp: ts(2))))),
            FDConvStore.Record(id: ids[3], parentId: ids[2], body: .message(.assistant(PIAssistantMessage(content: [.thinking(.init(thinking: "pondering \(unique)"))], api: "", provider: "", model: "", stopReason: "stop", timestamp: ts(3), fd: MessageFD(placeholder: placeholder))))),
            FDConvStore.Record(id: ids[4], parentId: ids[3], body: .message(.assistant(PIAssistantMessage(content: [.text(.init(text: "It is 39 per month \(unique)."))], api: "", provider: "", model: "", stopReason: "stop", timestamp: ts(4))))),
            FDConvStore.Record(id: ids[5], parentId: ids[4], body: .message(.user(PIUserMessage(content: .text("Draw it \(unique)"), timestamp: ts(5))))),
            FDConvStore.Record(id: ids[6], parentId: ids[5], body: .message(.assistant(PIAssistantMessage(content: [.text(.init(text: " \n")), .image(.init(data: "", mimeType: "image/png", fd: BlockFD(kind: "image", name: "chart.png", id: UUID().uuidString)))], api: "", provider: "", model: "", stopReason: "stop", timestamp: ts(6))))),
            FDConvStore.Record(id: ids[7], parentId: ids[6], body: .message(.user(PIUserMessage(content: .text("And per year \(unique)?"), timestamp: ts(7))))),
            FDConvStore.Record(id: ids[8], parentId: ids[7], body: .message(.assistant(PIAssistantMessage(content: [.text(.init(text: ReplyErrorDocument.document(for: failure)))], api: "", provider: "", model: "", stopReason: "error", errorMessage: failure, timestamp: ts(8))))),
        ])
        session.refreshContentsFromDatabase()
        await FlowDownTestContext.flushConversation(conversation.id)

        let question = try #require(session.message(for: ids[0]))
        let toolOnly = try #require(session.message(for: ids[1]))
        let thoughtThenTool = try #require(session.message(for: ids[3]))
        let answer = try #require(session.message(for: ids[4]))
        let drawRequest = try #require(session.message(for: ids[5]))
        let picture = try #require(session.message(for: ids[6]))
        let followUp = try #require(session.message(for: ids[7]))
        let failed = try #require(session.message(for: ids[8]))

        let filter = ConversationArchive.hiddenReplies
        #expect(filter.failurePrefix == ReplyErrorDocument.prefix)
        #expect(filter.isEmptyReply("") && filter.isEmptyReply(" \n") && filter.isEmptyReply("\n\(placeholder)\n") && !filter.isEmptyReply("39"))

        // Without the option every chat message is still read and counted.
        let everything = ConversationArchive.chatMessageTexts(in: conversation.id)
        #expect(everything.map(\.id) == [question, toolOnly, thoughtThenTool, answer, drawRequest, picture, followUp, failed].map(\.id))
        #expect(ConversationArchive.chatMessageActivity()[conversation.id]?.messageCount == everything.count)

        let shown = ConversationArchive.chatMessageTexts(in: conversation.id, includesReasoning: false, hidesEmptyAndFailedReplies: true)
        #expect(shown.map(\.id) == [question, answer, drawRequest, picture, followUp].map(\.id))
        #expect(shown.first { $0.id == picture.id }?.document == "")
        #expect(ConversationArchive.chatMessageActivity(hidesEmptyAndFailedReplies: true)[conversation.id]?.messageCount == shown.count)
        #expect(ConversationToolsShared.loadDigests().first { $0.id == conversation.id }?.messageCount == 5)
        let withReasoning = ConversationArchive.chatMessageTexts(in: conversation.id, includesReasoning: true, hidesEmptyAndFailedReplies: true)
        #expect(withReasoning.map(\.id) == [question, thoughtThenTool, answer, drawRequest, picture, followUp].map(\.id))
        #expect(withReasoning.first { $0.id == thoughtThenTool.id }.map { $0.document.isEmpty && $0.reasoningContent == "pondering \(unique)" } == true)

        // Error text and placeholders are not searchable; the plain chat text still is.
        for terms in [["\(unique)-FAILED"], ["api.example.com"], ConversationSearch.terms(from: placeholder)] {
            #expect(ConversationSearch.hits(in: everything, terms: terms).total == 1, "\(terms)")
            #expect(ConversationSearch.hits(in: shown, terms: terms).total == 0, "\(terms)")
        }
        let api = ScriptConversationAPI(currentID: nil)
        let failureSearch = try api.search(["\(unique)-FAILED", ["includeCurrent": true, "limit": 20]]) { false }
        #expect((failureSearch["matches"] as? [Any])?.isEmpty == true && (failureSearch["note"] as? String)?.hasPrefix("No conversations matched") == true)
        let priceSearch = try api.search(["price \(unique)", ["includeCurrent": true, "limit": 20]]) { false }
        let priceMatch = try #require((priceSearch["matches"] as? [[String: Any]])?.first { $0["id"] as? String == conversation.id })
        #expect(priceMatch["title"] as? String == "Noise \(unique)" && priceMatch["messageCount"] as? Int == 5 && priceMatch["matchingMessages"] as? Int == 1)

        let assistantLabel = "**\(String(localized: "Assistant"))**"
        let userLabel = "**\(String(localized: "User"))**"
        func occurrences(of label: String, in text: String) -> Int { text.components(separatedBy: label).count - 1 }
        let hiddenTexts = ["```error", "api.example.com", failure, placeholder, "pondering", "tool output"]

        let fullRead = try api.read([conversation.id])
        let read = try #require(fullRead["text"] as? String)
        #expect(fullRead["messageCount"] as? Int == 5 && occurrences(of: assistantLabel, in: read) == 2 && occurrences(of: userLabel, in: read) == 3)
        #expect(read.contains("It is 39 per month \(unique).") && read.contains("chart.png"))
        for hidden in hiddenTexts {
            #expect(!read.contains(hidden), "\(hidden)")
        }

        let reasoningResult = try api.read([conversation.id, ["includeReasoning": true]])
        let reasoningRead = try #require(reasoningResult["text"] as? String)
        #expect(reasoningResult["messageCount"] as? Int == 6 && reasoningRead.contains("pondering \(unique)") && occurrences(of: assistantLabel, in: reasoningRead) == 3)
        #expect(!reasoningRead.contains(placeholder) && !reasoningRead.contains("api.example.com"))

        let lastReply = try #require(try api.read([conversation.id, ["mode": "last_reply"]])["text"] as? String)
        #expect(lastReply == "It is 39 per month \(unique).")

        // Paging walks the same filtered transcript the full read returns.
        let digest = ConversationDigest(conversation: conversation, messages: shown)
        let attachments = ConversationArchive.attachmentNames(in: conversation.id, forMessages: shown.map(\.id))
        func page(offset: Int, length: Int) throws -> (value: [String: Any], slice: ConversationTextSlice) {
            let request = ScriptConversationAPI.ReadRequest(conversationID: conversation.id, mode: .paged, offset: offset, maxLength: length, includeReasoning: false)
            return try ScriptConversationAPI.readResult(digest: digest, messages: shown, attachmentNames: attachments, request: request)
        }
        let whole = try page(offset: 0, length: ConversationReader.lengthRange.upperBound)
        #expect(whole.slice.nextOffset == nil && whole.slice.text == read)
        var offset = 0
        var pages = ""
        while true {
            let next = try page(offset: offset, length: 40)
            #expect(next.slice.startOffset == offset && next.slice.totalLength == whole.slice.totalLength)
            pages += next.slice.text
            guard let following = next.slice.nextOffset else { break }
            #expect(next.value["nextOffset"] as? Int == following && (next.value["note"] as? String)?.hasSuffix("{mode: \"paged\", offset: \(following)} to continue.") == true)
            offset = following
        }
        #expect(pages == whole.slice.text)

        // Shortcuts keep every chat message, placeholders and failures included, exactly as before.
        let formatter = ConversationArchive.shortDateFormatter()
        func entry(_ message: Message, _ body: String) -> String {
            "\(message.role == .user ? userLabel : assistantLabel) [\(formatter.string(from: message.creation))]\n\(body)"
        }
        let reasoningLine = String(localized: "(Reasoning) \(thoughtThenTool.reasoningContent)")
        let expected = [
            "# Noise \(unique)",
            entry(question, "What is the price \(unique)?"),
            entry(toolOnly, ""),
            entry(thoughtThenTool, "\(placeholder)\n\n\(reasoningLine)"),
            entry(answer, "It is 39 per month \(unique)."),
            entry(drawRequest, "Draw it \(unique)"),
            entry(picture, ""),
            entry(followUp, "And per year \(unique)?"),
            entry(failed, ReplyErrorDocument.document(for: failure)),
        ].joined(separator: "\n\n")
        #expect(try ShortcutUtilities.conversationTranscript(for: conversation) == expected)
        #expect(try ShortcutUtilities.latestReply(for: conversation) == ReplyErrorDocument.document(for: failure))
    }

    @Test
    @MainActor
    func `one flowdown_script run searches, reads and lists around the current conversation and still reaches Objective-C`() async throws {
        let unique = UUID().uuidString
        try await ConvTest.withSession(title: "Current \(unique)") { current, session in
            let (neighbour, neighbourSession, neighbourStore) = try await openDataAreaSession(title: "Pricing \(unique)")
            defer { ConversationManager.shared.deleteConversation(identifier: neighbour.id) }
            let start = Date().addingTimeInterval(-300)
            let startMs = ConversationTimestamp.milliseconds(of: start)
            let qId = FDConvStore.newId()
            let aId = FDConvStore.newId()
            try neighbourStore.append([
                FDConvStore.Record(id: qId, parentId: neighbourStore.tree.activeLeafId, body: .message(.user(PIUserMessage(content: .text("我们定的价格是 每月 39 元 \(unique)"), timestamp: startMs)))),
                FDConvStore.Record(id: aId, parentId: qId, body: .message(.assistant(PIAssistantMessage(content: [.text(.init(text: "好的，每月 39 元。"))], api: "", provider: "", model: "", stopReason: "stop", timestamp: startMs + 60_000)))),
            ])
            neighbourSession.refreshContentsFromDatabase()
            let question = try #require(neighbourSession.message(for: qId))
            ConvTest.append(session, .user, "去隔壁对话找一下我们定的价格 \(unique)")
            session.save()
            await FlowDownTestContext.flushConversation(neighbour.id)
            await FlowDownTestContext.flushConversation(current.id)

            let tool = MTFlowDownScriptTool()
            let context = ModelToolContext(session: session, row: nil)
            let script = """
            var found = FlowDown.searchConversations('\(unique)');
            var match = found.matches[0];
            var reply = FlowDown.readConversation(match, {mode: 'last_reply'});
            var transcript = FlowDown.readConversation(match.hits[0].link);
            var fromHit = FlowDown.readConversation(match.hits[0], {mode: 'last_reply'});
            var listed = FlowDown.listConversations({limit: 50});
            var everything = FlowDown.listConversations({limit: 50, includeCurrent: true});
            var errors = [
              function () { FlowDown.readConversation('missing-\(unique)'); },
              function () { FlowDown.listConversations({limit: 'many'}); },
              function () { FlowDown.searchConversations(''); },
              function () { FlowDown.readConversation(ObjC.classes.NSObject.new()); },
            ].map(function (f) { try { f(); return 'no error'; } catch (e) { return e.message; } });
            console.log(match.title);
            ({
              matches: found.matches.map(function (m) { return m.id; }),
              arrays: Array.isArray(found.matches) && Array.isArray(match.hits),
              hit: match.hits[0].url,
              reply: reply.text,
              fromHit: fromHit.id === match.id && fromHit.text === reply.text,
              transcript: transcript.text.indexOf('我们定的价格是 每月 39 元') >= 0 && transcript.nextOffset === null,
              listed: listed.some(function (c) { return c.id === match.id; }),
              listedCurrent: listed.some(function (c) { return c.id === '\(current.id)'; }),
              current: everything.filter(function (c) { return c.current === true; }).map(function (c) { return c.id; }),
              brightness: typeof ObjC.use('UIScreen').mainScreen().brightness(),
              frozen: Object.isFrozen(FlowDown),
              errors: errors
            })
            """
            let output = try await tool.execute(ModelToolArguments(object: ["script": script, "timeout": 30]), context: context).text
            // The citation reminder comes first, so a long result cut at the end never takes it along.
            let prefix = ConversationToolsShared.linkInstruction + "\n\nConsole output:\nPricing \(unique)\n\nResult: "
            #expect(output.hasPrefix(prefix), "\(output)")
            let body = String(output.dropFirst(prefix.count))
            let result = try #require(try JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any])
            #expect(result["matches"] as? [String] == [neighbour.id] && result["arrays"] as? Bool == true)
            #expect(result["hit"] as? String == "flowdown://conversation/\(neighbour.id)?message=\(question.id)")
            #expect(result["reply"] as? String == "好的，每月 39 元。" && result["transcript"] as? Bool == true && result["fromHit"] as? Bool == true)
            #expect(result["listed"] as? Bool == true && result["listedCurrent"] as? Bool == false && result["current"] as? [String] == [current.id])
            #expect(result["brightness"] as? String == "number" && result["frozen"] as? Bool == true)
            #expect(result["errors"] as? [String] == [
                "Conversation not found. It may have been deleted.",
                "limit must be an integer.",
                "searchConversations needs a query string, such as searchConversations('price').",
                "An argument of FlowDown.readConversation is an Objective-C object, which cannot be passed here",
            ])

            // Without a conversation of its own nothing is left out, and a run that returned no conversations gets no reminder.
            let headless = try await tool.execute(ModelToolArguments(object: ["script": "FlowDown.searchConversations('\(unique)').matches.map(function (m) { return m.id; }).sort()"]), context: .headless)
            let both = [current.id, neighbour.id].sorted()
            #expect(headless.text == ConversationToolsShared.linkInstruction + "\n\nResult: [\"\(both[0])\",\"\(both[1])\"]")
            let quiet = try await tool.execute(ModelToolArguments(object: ["script": "try { FlowDown.readConversation('missing-\(unique)') } catch (e) { e.message }"]), context: context)
            #expect(quiet.text == "Result: Conversation not found. It may have been deleted.")
            do {
                _ = try await tool.execute(ModelToolArguments(object: ["script": "FlowDown.readConversation('missing-\(unique)')"]), context: context)
                Issue.record("expected the read to fail")
            } catch {
                #expect(error.localizedDescription.contains("Conversation not found. It may have been deleted."))
            }
        }
    }

    @Test
    @MainActor
    func `only a call that returned a conversation adds the citation reminder`() async throws {
        let empty = ScriptConversationAPI(currentID: nil, digests: { [] }, searchMessages: { _ in [] })
        let script = "[FlowDown.listConversations().length, FlowDown.searchConversations('price').matches.length, (function () { try { return FlowDown.readConversation('missing-' + Date.now()); } catch (e) { return 'threw'; } })()]"
        let nothing = await MTFlowDownScriptTool.run(.init(script: script, timeout: 10), globals: [ScriptConversationAPI.globalName: empty.functions])
        #expect(nothing.text == "[0,0,\"threw\"]" && !empty.returnedConversations, "\(nothing.text)")
        #expect(try MTFlowDownScriptTool.output(for: nothing, timeout: 10, citesConversations: empty.returnedConversations).text == "Result: [0,0,\"threw\"]")

        let unique = UUID().uuidString
        let one = ConversationDigest(id: "fake-\(unique)", title: "Pricing", creation: .now, isFavorite: false, messageCount: 1, lastActivity: .now)
        let record = MessageTextRecord(id: "m-\(unique)", conversationId: one.id, role: .user, creation: .now, document: "price is 39", reasoningContent: "")
        for call in ["FlowDown.listConversations().length", "FlowDown.searchConversations('price').matches.length"] {
            let api = ScriptConversationAPI(currentID: nil, digests: { [one] }, searchMessages: { _ in [record] })
            let outcome = await MTFlowDownScriptTool.run(.init(script: call, timeout: 10), globals: [ScriptConversationAPI.globalName: api.functions])
            #expect(outcome.text == "1" && api.returnedConversations, "\(call)")
            #expect(try MTFlowDownScriptTool.output(for: outcome, timeout: 10, citesConversations: api.returnedConversations).text == ConversationToolsShared.linkInstruction + "\n\nResult: 1")
        }
    }

    @Test
    @MainActor
    func `a full page of quote and line break heavy text reaches the model whole, with its paging details after the reminder`() async throws {
        let unique = UUID().uuidString
        let (conversation, session, store) = try await openDataAreaSession(title: "Quotes \(unique)")
        defer { ConversationManager.shared.deleteConversation(identifier: conversation.id) }
        let heavy = String(repeating: "\"\n\\\t", count: 9000)
        let start = Date().addingTimeInterval(-600)
        let startMs = ConversationTimestamp.milliseconds(of: start)
        var parentId = store.tree.activeLeafId
        var expectedDocs: [String] = []
        var records: [FDConvStore.Record] = []
        for index in 0 ..< 4 {
            let recId = FDConvStore.newId()
            let doc = "\(index) \(unique)\n" + heavy
            expectedDocs.append(doc)
            let ms = startMs + Int64(index) * 60_000
            let body: ConversationEntryBody = if index % 2 == 0 {
                .message(.user(PIUserMessage(content: .text(doc), timestamp: ms)))
            } else {
                .message(.assistant(PIAssistantMessage(content: [.text(.init(text: doc))], api: "", provider: "", model: "", stopReason: "stop", timestamp: ms)))
            }
            records.append(FDConvStore.Record(id: recId, parentId: parentId, body: body))
            parentId = recId
        }
        try store.append(records)
        session.refreshContentsFromDatabase()
        await FlowDownTestContext.flushConversation(conversation.id)

        let tool = MTFlowDownScriptTool()
        var offset = 0
        var pages = 0
        var collected = ""
        var totalLength = 0
        repeat {
            let script = "FlowDown.readConversation('\(conversation.id)', {mode: 'paged', offset: \(offset), maxLength: 60000})"
            let output = try await tool.execute(ModelToolArguments(object: ["script": script, "timeout": 30]), context: .headless)
            let prefix = ConversationToolsShared.linkInstruction + "\n\nResult: "
            #expect(output.text.hasPrefix(prefix) && output.modelText == output.text && !output.text.contains("[truncated"))
            let page = try #require(try JSONSerialization.jsonObject(with: Data(output.text.dropFirst(prefix.count).utf8)) as? [String: Any])
            let text = try #require(page["text"] as? String)
            #expect(try JSONSerialization.data(withJSONObject: page).count <= ConversationReader.maxOutputBytes)
            #expect(page["offset"] as? Int == offset && page["endOffset"] as? Int == offset + text.count && !text.isEmpty)
            totalLength = page["totalLength"] as? Int ?? 0
            collected += text
            pages += 1
            guard let next = page["nextOffset"] as? Int else {
                #expect(page["nextOffset"] is NSNull)
                break
            }
            #expect(next == offset + text.count && (page["note"] as? String)?.hasSuffix("{mode: \"paged\", offset: \(next)} to continue.") == true)
            offset = next
        } while pages < 10
        #expect(pages > 2 && collected.count == totalLength)

        // The pages join up to the very transcript a read of everything at once would cut them from.
        let stored = ConversationArchive.chatMessageTexts(in: conversation.id, includesReasoning: false, hidesEmptyAndFailedReplies: true)
        #expect(stored.map(\.document) == expectedDocs)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        let expected = ConversationArchive.transcript(title: "", messages: stored, options: .init(includesReasoning: false, dateFormatter: formatter))
        let same = collected.commonPrefix(with: expected, options: .literal).count
        #expect(collected == expected, "first difference at \(same): \(String(collected.dropFirst(same).prefix(12)).debugDescription) vs \(String(expected.dropFirst(same).prefix(12)).debugDescription)")
    }

    @Test
    @MainActor
    func `in-app links never create a conversation, fill a draft, or send`() async throws {
        try await STTest.withNoGuideMessage {
            let before = Set(ConversationManager.shared.snapshotActiveConversations().map(\.id))
            for raw in ["flowdown://new/Draft%20only", "flowdown://new", "flowdown://models/exchange?stage=handshake"] {
                let url = try #require(URL(string: raw))
                #expect(FlowDownLinkRouter.openInApp(url, referencingView: nil), "\(raw)")
            }
            let web = try #require(URL(string: "https://example.com"))
            #expect(!FlowDownLinkRouter.openInApp(web, referencingView: nil))
            try await Task.sleep(for: .seconds(1))
            let after = ConversationManager.shared.snapshotActiveConversations()
            #expect(Set(after.map(\.id)) == before)
            for conversation in after {
                #expect(ConversationManager.shared.getRichEditorObject(identifier: conversation.id)?.text != "Draft only")
                #expect(!ConversationManager.shared.message(within: conversation.id).contains { $0.document == "Draft only" })
            }
        }
    }
}
