@testable import FlowDown
import Foundation
import MarkdownView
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

struct ConversationToolsTests {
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

        let request = try MTListConversationsTool.parse(ModelToolArguments(json: "{}"))
        #expect(request == .init(limit: 10, includeCurrent: false, favoritesOnly: false))
        #expect(try MTListConversationsTool.parse(ModelToolArguments(json: #"{"limit":500}"#)).limit == ConversationRecents.limitRange.upperBound)
        #expect(throws: (any Error).self) { try MTListConversationsTool.parse(ModelToolArguments(json: #"{"include_current":"maybe"}"#)) }

        let text = MTListConversationsTool.format(selected, summaries: ["next": "Pricing"], request: request, currentID: "current", timeZone: utc)
        #expect(text.contains("The first one is the neighbouring conversation"))
        #expect(text.contains("link: [Conversation next](flowdown://conversation/next)") && text.contains("summary: Pricing"))
        let nextRange = try #require(text.range(of: "Conversation next"))
        let favRange = try #require(text.range(of: "Conversation fav"))
        #expect(nextRange.lowerBound < favRange.lowerBound)
        #expect(MTListConversationsTool.format([], summaries: [:], request: request, currentID: nil).contains("No other conversations"))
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

        let request = try MTSearchConversationsTool.parse(ModelToolArguments(json: #"{"query":"price"}"#))
        #expect(request.limit == ConversationSearch.defaultLimit && !request.includeCurrent)
        #expect(throws: (any Error).self) { try MTSearchConversationsTool.parse(ModelToolArguments(json: "{}")) }

        let text = MTSearchConversationsTool.format(limited, request: request, timeZone: utc)
        #expect(text.contains("link: [Conversation c0](flowdown://conversation/c0)"))
        #expect(text.contains("message link: [Conversation c0](flowdown://conversation/c0?message=c0-m)"))
        #expect(text.contains("[user, 2027-01-15 08:00] price for c0"))
        #expect(MTSearchConversationsTool.format(cancelled, request: request).contains("stopped early"))
    }

    @Test
    func `read pages by character offset and keeps every result within 64 KB`() throws {
        let first = ConversationReader.slice("abcdefghij", offset: 0, maxCharacters: 4)
        #expect(first.text == "abcd" && first.nextOffset == 4)
        #expect(ConversationReader.pagingNote(for: first, mode: .paged)?.contains("offset=4") == true)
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
        for json in [
            #"{"conversation_id":"big"}"#,
            #"{"conversation_id":"big","mode":"paged","max_length":60000,"include_reasoning":true}"#,
            #"{"conversation_id":"<flowdown://conversation/big>","mode":"last_reply"}"#,
        ] {
            let request = try MTReadConversationTool.parse(ModelToolArguments(json: json))
            #expect(request.conversationID == "big")
            let rendered = MTReadConversationTool.render(digest: big, messages: messages, attachmentNames: [:], request: request, timeZone: utc)
            #expect(rendered.output.utf8.count <= ConversationReader.maxOutputBytes)
            #expect(rendered.output.contains("flowdown://conversation/big"))
        }

        let small = [
            record("s1", .user, "What is the price?", minute: 0, in: "small"),
            record("s2", .assistant, "每月 39 元", minute: 1, in: "small", reasoning: "SECRET-REASONING"),
        ]
        let all = try MTReadConversationTool.parse(ModelToolArguments(json: #"{"conversation_id":"small"}"#))
        #expect(all.mode == .all && all.offset == 0 && !all.includeReasoning)
        let transcript = MTReadConversationTool.render(digest: digest("small", minutesAgo: 1), messages: small, attachmentNames: ["s1": ["invoice.pdf"]], request: all, timeZone: utc)
        #expect(transcript.output.contains("每月 39 元") && transcript.output.contains("invoice.pdf") && !transcript.output.contains("SECRET-REASONING"))
        #expect(transcript.slice.nextOffset == nil)
        let reasoning = try MTReadConversationTool.parse(ModelToolArguments(json: #"{"conversation_id":"small","include_reasoning":true}"#))
        #expect(MTReadConversationTool.render(digest: digest("small", minutesAgo: 1), messages: small, attachmentNames: [:], request: reasoning).output.contains("SECRET-REASONING"))
        let reply = try MTReadConversationTool.parse(ModelToolArguments(json: #"{"conversation_id":"small","mode":"last_reply"}"#))
        let replyOutput = MTReadConversationTool.render(digest: digest("small", minutesAgo: 1), messages: small, attachmentNames: [:], request: reply).output
        #expect(replyOutput.contains("每月 39 元") && !replyOutput.contains("What is the price?"))

        #expect(throws: (any Error).self) { try MTReadConversationTool.parse(ModelToolArguments(json: "{}")) }
        #expect(throws: (any Error).self) { try MTReadConversationTool.parse(ModelToolArguments(json: #"{"conversation_id":"x","mode":"everything"}"#)) }
        #expect(try MTReadConversationTool.parse(ModelToolArguments(json: #"{"conversation_id":"x","mode":"paged"}"#)).maxLength == ConversationReader.defaultPagedLength)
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
struct ConversationToolsStorageTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    @Test
    @MainActor
    func `tools read only chat text and never see deleted conversations`() async throws {
        let unique = UUID().uuidString
        let start = Date().addingTimeInterval(-600)
        let kept = sdb.conversationMake { $0.update(\.title, to: "Kept \(unique)") }
        let deleted = sdb.conversationMake { $0.update(\.title, to: "Deleted \(unique)") }
        defer { ConversationManager.shared.deleteConversation(identifier: kept.id) }
        sdb.messagePut(messages: [
            sdb.makeMessage(with: kept.id) {
                $0.update(\.role, to: .user)
                $0.update(\.creation, to: start)
                $0.update(\.document, to: "price \(unique) is 39 per month")
            },
            sdb.makeMessage(with: kept.id) {
                $0.update(\.role, to: .assistant)
                $0.update(\.creation, to: start.addingTimeInterval(60))
                $0.update(\.document, to: "Agreed on 39 \(unique)")
                $0.update(\.reasoningContent, to: "hidden reasoning \(unique)")
            },
            sdb.makeMessage(with: kept.id) {
                $0.update(\.role, to: .toolHint)
                $0.update(\.creation, to: start.addingTimeInterval(120))
                $0.update(\.document, to: "tool output \(unique)")
            },
            sdb.makeMessage(with: deleted.id) {
                $0.update(\.role, to: .user)
                $0.update(\.document, to: "price \(unique) is 99 per month")
            },
        ])
        let removedMessage = sdb.makeMessage(with: kept.id) {
            $0.update(\.role, to: .user)
            $0.update(\.creation, to: start.addingTimeInterval(180))
            $0.update(\.document, to: "price \(unique) was 59 before")
        }
        sdb.messagePut(messages: [removedMessage])
        sdb.delete(messageIdentifier: removedMessage.objectId)
        ConversationManager.shared.deleteConversation(identifier: deleted.id)

        let texts = ConversationArchive.chatMessageTexts(in: kept.id)
        #expect(texts.map(\.role) == [.user, .assistant] && texts.last?.reasoningContent == "hidden reasoning \(unique)")
        #expect(ConversationArchive.chatMessageTexts(in: kept.id, includesReasoning: false).map(\.reasoningContent) == ["", ""])
        let digests = ConversationToolsShared.loadDigests()
        #expect(digests.contains { $0.id == kept.id && $0.messageCount == 2 } && !digests.contains { $0.id == deleted.id })

        let search = try await MTSearchConversationsTool().execute(ModelToolArguments(json: #"{"query":"price \#(unique)","limit":20}"#), context: .headless)
        #expect(search.text.contains("Kept \(unique)") && !search.text.contains("Deleted \(unique)") && !search.text.contains("is 99 per month"))
        #expect(!search.text.contains("was 59 before"))
        #expect(search.text.contains("flowdown://conversation/\(kept.id)?message=\(texts[0].id)"))

        let read = try await MTReadConversationTool().execute(ModelToolArguments(json: #"{"conversation_id":"\#(kept.id)"}"#), context: .headless)
        #expect(read.text.contains("Agreed on 39 \(unique)") && !read.text.contains("hidden reasoning") && !read.text.contains("tool output"))
        await #expect(throws: (any Error).self) {
            try await MTReadConversationTool().execute(ModelToolArguments(json: #"{"conversation_id":"\#(deleted.id)"}"#), context: .headless)
        }

        let list = try await MTListConversationsTool().execute(ModelToolArguments(json: #"{"limit":50,"include_current":true}"#), context: .headless)
        #expect(!list.text.contains("Deleted \(unique)"))
    }

    @Test
    @MainActor
    func `tools leave out tool-only turns and failed replies, count only what they show, and Shortcuts keep the full transcript`() async throws {
        let unique = UUID().uuidString
        let start = Date(timeIntervalSince1970: (Date().timeIntervalSince1970 / 60).rounded(.down) * 60 - 3600)
        let placeholder = String(localized: "Thinking finished without output any content.")
        let failure = "Provider returned 503 from https://api.example.com/v1/chat \(unique)-FAILED"
        let conversation = sdb.conversationMake { $0.update(\.title, to: "Noise \(unique)") }
        defer { ConversationManager.shared.deleteConversation(identifier: conversation.id) }
        func message(_ role: Message.Role, minute: Double, _ document: String, reasoning: String = "") -> Message {
            let made = sdb.makeMessage(with: conversation.id, skipSave: true) {
                $0.update(\.role, to: role)
                $0.update(\.document, to: document)
                $0.update(\.reasoningContent, to: reasoning)
            }
            made.update(\.creation, to: start.addingTimeInterval(minute * 60))
            return made
        }
        let question = message(.user, minute: 0, "What is the price \(unique)?")
        let toolOnly = message(.assistant, minute: 1, "")
        let toolOutput = message(.toolHint, minute: 2, "tool output \(unique)")
        let thoughtThenTool = message(.assistant, minute: 3, placeholder, reasoning: "pondering \(unique)")
        let answer = message(.assistant, minute: 4, "It is 39 per month \(unique).")
        let drawRequest = message(.user, minute: 5, "Draw it \(unique)")
        let picture = message(.assistant, minute: 6, " \n")
        let followUp = message(.user, minute: 7, "And per year \(unique)?")
        let failed = message(.assistant, minute: 8, ReplyErrorDocument.document(for: failure))
        sdb.messagePut(messages: [question, toolOnly, toolOutput, thoughtThenTool, answer, drawRequest, picture, followUp, failed])
        _ = sdb.attachmentMake(with: picture.id) { $0.update(\.name, to: "chart.png") }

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
        let failureSearch = try await MTSearchConversationsTool().execute(
            ModelToolArguments(json: #"{"query":"\#(unique)-FAILED","include_current":true,"limit":20}"#), context: .headless,
        )
        #expect(failureSearch.text.contains("No conversations matched") && !failureSearch.text.contains(conversation.id))
        let priceSearch = try await MTSearchConversationsTool().execute(
            ModelToolArguments(json: #"{"query":"price \#(unique)","include_current":true,"limit":20}"#), context: .headless,
        )
        #expect(priceSearch.text.contains("Noise \(unique)") && priceSearch.text.contains("messages: 5") && priceSearch.text.contains("matching messages: 1"))

        let assistantLabel = "**\(String(localized: "Assistant"))**"
        let userLabel = "**\(String(localized: "User"))**"
        func occurrences(of label: String, in text: String) -> Int { text.components(separatedBy: label).count - 1 }
        let hiddenTexts = ["```error", "api.example.com", failure, placeholder, "pondering", "tool output"]

        let read = try await MTReadConversationTool().execute(ModelToolArguments(json: #"{"conversation_id":"\#(conversation.id)"}"#), context: .headless).text
        #expect(read.contains("messages: 5") && occurrences(of: assistantLabel, in: read) == 2 && occurrences(of: userLabel, in: read) == 3)
        #expect(read.contains("It is 39 per month \(unique).") && read.contains("chart.png"))
        for hidden in hiddenTexts {
            #expect(!read.contains(hidden), "\(hidden)")
        }

        let reasoningRead = try await MTReadConversationTool().execute(
            ModelToolArguments(json: #"{"conversation_id":"\#(conversation.id)","include_reasoning":true}"#), context: .headless,
        ).text
        #expect(reasoningRead.contains("messages: 6") && reasoningRead.contains("pondering \(unique)") && occurrences(of: assistantLabel, in: reasoningRead) == 3)
        #expect(!reasoningRead.contains(placeholder) && !reasoningRead.contains("api.example.com"))

        let lastReply = try await MTReadConversationTool().execute(
            ModelToolArguments(json: #"{"conversation_id":"\#(conversation.id)","mode":"last_reply"}"#), context: .headless,
        ).text
        #expect(lastReply.contains("It is 39 per month \(unique).") && !lastReply.contains("api.example.com"))

        // Paging walks the same filtered transcript the full read returns.
        let digest = ConversationDigest(conversation: conversation, messages: shown)
        let attachments = sdb.attachmentNames(forMessages: shown.map(\.id))
        func page(offset: Int, length: Int) -> (output: String, slice: ConversationTextSlice) {
            let request = MTReadConversationTool.Request(conversationID: conversation.id, mode: .paged, offset: offset, maxLength: length, includeReasoning: false)
            return MTReadConversationTool.render(digest: digest, messages: shown, attachmentNames: attachments, request: request)
        }
        let whole = page(offset: 0, length: ConversationReader.lengthRange.upperBound)
        #expect(whole.slice.nextOffset == nil && read.contains(whole.slice.text))
        var offset = 0
        var pages = ""
        while true {
            let next = page(offset: offset, length: 40)
            #expect(next.slice.startOffset == offset && next.slice.totalLength == whole.slice.totalLength)
            pages += next.slice.text
            guard let following = next.slice.nextOffset else { break }
            #expect(next.output.contains("offset=\(following)"))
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
    func `in-app links never create a conversation, fill a draft, or send`() async throws {
        try await STTest.withNoGuideMessage {
            let before = Set(sdb.conversationList().map(\.id))
            for raw in ["flowdown://new/Draft%20only", "flowdown://new", "flowdown://models/exchange?stage=handshake"] {
                let url = try #require(URL(string: raw))
                #expect(FlowDownLinkRouter.openInApp(url, referencingView: nil), "\(raw)")
            }
            let web = try #require(URL(string: "https://example.com"))
            #expect(!FlowDownLinkRouter.openInApp(web, referencingView: nil))
            try await Task.sleep(for: .seconds(1))
            let after = sdb.conversationList()
            #expect(Set(after.map(\.id)) == before)
            for conversation in after {
                #expect(ConversationManager.shared.getRichEditorObject(identifier: conversation.id)?.text != "Draft only")
                #expect(!sdb.listMessages(within: conversation.id).contains { $0.document == "Draft only" })
            }
        }
    }
}
