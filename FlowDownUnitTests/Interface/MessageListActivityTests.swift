@testable import ChatClientKit
@preconcurrency @testable import FlowDown
import Foundation
import Litext
import LitextAnimation
import MarkdownView
import Storage
import Testing
import UIKit

private let placeholderDoc = String(localized: "Thinking finished without output any content.")

private func makeSearchStatus(queries: [String] = [], results: Int? = nil, progress: Double = 0, currentQuery: Int = 0, websites: Int = 0, sources: Int = 0) -> Message.WebSearchStatus {
    var status = Message.WebSearchStatus()
    status.queries = queries
    status.currentQuery = currentQuery
    status.numberOfWebsites = websites
    status.numberOfResults = results ?? sources
    status.proccessProgress = progress
    if sources > 0 { status.searchResults = (0 ..< sources).map { .init(title: "Source \($0)", url: URL(string: "https://\($0).example.com/page")!) } }
    return status
}

@Suite(.serialized)
@MainActor
struct MessageListInlineStepsTests {
    @Test
    func `running turn toggles between banner and inline steps at measured row height`() async throws {
        try await withTurn(running: true) { session, ids in
            let listView = MessageListView()
            listView.session = session
            let unchanged = listView.entries(from: session.messages, isExecuting: true)
            let off = listView.entries(from: session.messages, isExecuting: true, showsSteps: false)
            #expect(off == unchanged)

            let offSummary = try #require(off.compactMap(\.activity).first)
            #expect(!offSummary.showsSteps && offSummary.inlineSteps.isEmpty && offSummary.title == String(localized: "Executing tool…"))
            #expect(offSummary.reasons == [ids.runningCall: "Read the second page"] && offSummary.banner == "Read the second page")

            let font = UIFont.preferredFont(forTextStyle: .body)
            let footnote = UIFont.preferredFont(forTextStyle: .footnote)
            #expect(ActivitySummaryView.height(for: offSummary, font: font, stepFont: footnote, width: 320) == ActivitySummaryView.headerHeight(font: font) + ActivitySummaryView.bannerSpacing + MessageBannerView.height)

            let onSummary = try #require(listView.entries(from: session.messages, isExecuting: true, showsSteps: true).compactMap(\.activity).first)
            #expect(onSummary.showsSteps && onSummary.isRunning && onSummary.banner == nil && onSummary.title == String(localized: "Executing tool…"))
            #expect(onSummary.inlineSteps.map(\.kind) == [.thought, .call, .call, .thought, .call])
            #expect(onSummary.inlineSteps.map(\.text) == ["Look the dates up first.\n\nThen compare.", "Find the dates", "launch date: " + String(localized: "Browsed \(2) website(s)"), "One more page.", "Read the second page"])
            #expect(onSummary.inlineSteps.map(\.id) == onSummary.steps.map { if case let .tool(id, _) = $0 { "Tool.\(id)" } else { $0.id } })
            #expect(onSummary.reasons[ids.finishedCall] == "Find the dates")

            let theme = listView.theme
            let listWidth: CGFloat = 390
            let insets = MessageListView.listRowInsets(for: listWidth)
            let width = listWidth - insets.horizontal
            let height = ActivitySummaryView.height(for: onSummary, font: theme.fonts.body, stepFont: theme.fonts.footnote, width: width)
            let row = ActivitySummaryView(frame: CGRect(x: 0, y: 0, width: listWidth, height: height + insets.bottom))
            row.theme = theme
            row.show(onSummary)
            row.layoutIfNeeded()

            let labels = stepLabels(in: row).filter { !$0.isHidden }
            #expect(labels.count == 5 && labels.map(stepText) == onSummary.inlineSteps.map(\.text))
            #expect(labels.map { $0 is LTXAnimatableLabel } == onSummary.inlineSteps.map { $0.kind == .thought })
            #expect(labels.compactMap { $0 as? UILabel }.allSatisfy { $0.font == theme.fonts.footnote } && labels.allSatisfy { $0.frame.minX == 0 && $0.frame.width == width })

            let places = labels.map { stepPlace(of: $0, font: theme.fonts.footnote) }
            #expect(ActivityStepText.thoughtSetting(for: theme.fonts.footnote).drop < 1)
            #expect(abs((places.first?.minY ?? 0) - (ActivitySummaryView.headerHeight(font: theme.fonts.body) + ActivitySummaryView.bannerSpacing)) < 0.01)
            for (above, below) in zip(places, places.dropFirst()) { #expect(abs(below.minY - (above.maxY + ActivitySummaryView.bannerSpacing)) < 0.01) }
            #expect(abs((places.last?.maxY ?? 0) - height) < 0.01)

            var plain = onSummary
            plain.showsSteps = false
            row.show(plain)
            row.layoutIfNeeded()
            #expect(stepLabels(in: row).allSatisfy { $0.isHidden })
        }
    }

    @Test
    func `finished turn preserves row ids, lists steps, and falls back to tool name without reason`() async throws {
        try await withTurn(running: false) { session, _ in
            let off = session.listEntries(isExecuting: false, showsSteps: false)
            let on = session.listEntries(isExecuting: false, showsSteps: true)
            let offEntry = try #require(off.first { $0.activity != nil })
            let onEntry = try #require(on.first { $0.activity != nil })
            #expect(off.map(\.id) == on.map(\.id) && offEntry != onEntry && offEntry.hashValue != onEntry.hashValue)
            #expect(off.filter { $0.activity == nil } == on.filter { $0.activity == nil })
            let summary = try #require(onEntry.activity)
            #expect(!summary.isRunning && summary.inlineSteps.count == 5 && summary.banner == nil && summary.title == String(localized: "Thought for \(5) seconds and called \(3) tools"))
        }
        try await withTemporarySession { session in
            session.addUser("Go")
            session.addTool("Fetch Page", request: ToolRequest(name: "fetch", args: #"{"url":"https://example.com"}"#))
            let summary = try #require(session.activitySummaries(isExecuting: false, showsSteps: true).first)
            #expect(summary.inlineSteps.map(\.text) == ["Fetch Page"])
        }
    }

    @Test
    func `search steps match trace subtitles and truncate long queries to one line`() throws {
        let current = "AI news"
        let cases: [(Message.WebSearchStatus, Bool, String)] = [
            (makeSearchStatus(queries: ["科技新闻 2026年11月11日 今日头条"], results: 6, progress: 1), false, "科技新闻 2026年11月11日 今日头条: " + String(localized: "Browsed \(6) website(s)")),
            (makeSearchStatus(queries: ["科技新闻 今日", "AI news"], progress: 0, currentQuery: 1), false, ListFormatter.localizedString(byJoining: ["科技新闻 今日", "AI news"]) + ": " + String(localized: "Browsing \(current)") + "..."),
            (makeSearchStatus(queries: ["weather"]), true, "weather: " + String(localized: "Tool call was interrupted.")),
            (makeSearchStatus(queries: ["weather"], progress: -1), false, "weather: " + String(localized: "Failed to search")),
            (Message.WebSearchStatus(), false, String(localized: "Determining search keywords") + "..."),
            (makeSearchStatus(queries: ["first\n  second"], results: 6, progress: 1), false, "first second: " + String(localized: "Browsed \(6) website(s)")),
        ]
        for (status, interrupted, expected) in cases {
            var summary = MessageListView.ActivitySummary(startingWith: "s")
            summary.steps = [.webSearch("s", status: status, isInterrupted: interrupted)]
            summary.showsSteps = true
            let step = try #require(summary.inlineSteps.first)
            #expect(step.kind == .call && step.text == TraceStep(summary.steps[0], arguments: nil).subtitle && step.text == expected)
        }

        var summary = MessageListView.ActivitySummary(startingWith: "s")
        summary.steps = [.webSearch("s", status: makeSearchStatus(queries: [String(repeating: "a very long search query ", count: 20)], results: 8, progress: 1), isInterrupted: false)]
        summary.showsSteps = true
        let theme = MessageListView().theme
        let font = theme.fonts.footnote
        let oneLine = ActivityStepText.height(of: "a", wraps: false, font: font, width: 300)
        #expect(try ActivityStepText.height(of: #require(summary.inlineSteps.first), font: font, width: 300) == oneLine)
        let row = ActivitySummaryView(frame: CGRect(x: 0, y: 0, width: 300, height: ActivitySummaryView.height(for: summary, font: theme.fonts.body, stepFont: font, width: 300)))
        row.theme = theme
        row.show(summary)
        row.layoutIfNeeded()
        let labels = stepLabels(in: row).filter { !$0.isHidden }
        let label = labels.first as? UILabel
        #expect(labels.count == 1 && label?.numberOfLines == 1 && label?.lineBreakMode == .byTruncatingTail && label?.frame.height == oneLine && label?.text?.hasPrefix("a very long search query") == true)
    }

    @Test
    func `reason cache, thought throttle, upstream flush, and piece splitting`() async throws {
        let cache = MessageListView.ToolReasonCache()
        let message = Message(deviceId: "test")
        var decodes = 0
        for _ in 0 ..< 3 {
            #expect(cache.reason(for: message) { _ in
                decodes += 1
                return #"{"reason":"  Check it  "}"#
            } == "Check it")
        }
        #expect(decodes == 1)

        var throttle = MessageListView.InlineThoughtThrottle()
        let interval = MessageListView.InlineThoughtThrottle.interval
        func step(_ text: String, at now: TimeInterval, running: Bool = true, showsSteps: Bool = true) -> (String?, TimeInterval?) {
            var summary = MessageListView.ActivitySummary(startingWith: "m")
            summary.steps = [.thought("m", text: text)]
            summary.isRunning = running
            summary.showsSteps = showsSteps
            var entries: [MessageListView.Entry] = [.activity(summary)]
            let wait = throttle.apply(to: &entries, now: now)
            guard case let .thought(_, shown)? = entries.first?.activity?.steps.first else { return (nil, wait) }
            return (shown, wait)
        }
        let r1 = step("A", at: 10)
        let r2 = step("AB", at: 10 + interval / 2)
        let r3 = step("ABC", at: 10 + interval + 0.001)
        let r4 = step("X", at: 10 + interval + 0.01)
        let r5 = step("XYZ", at: 10 + interval + 0.02, running: false)
        _ = step("Q", at: 20, showsSteps: false)
        let r6 = step("QR", at: 20.01, showsSteps: false)
        #expect(r1.0 == "A" && r1.1 == nil && r2.0 == "A" && r2.1 != nil && abs((r2.1 ?? 0) - interval / 2) < 0.0001)
        #expect(r3.0 == "ABC" && r3.1 == nil && r4.0 == "X" && r4.1 == nil && r5.0 == "XYZ" && r5.1 == nil && r6.0 == "QR" && r6.1 == nil)

        try await withTemporarySession { session in
            session.addUser("Think")
            let thought = session.addAssistant(reasoning: "First")
            let listView = MessageListView()
            listView.session = session
            @MainActor
            func snapshot() -> MessageListView.InlineStepsUpstream.Snapshot {
                .init(entries: listView.entries(from: session.messages, isExecuting: true, showsSteps: true), scrolling: true, isLoading: "Loading")
            }
            func thoughtText(_ entries: [MessageListView.Entry]) -> String? {
                guard case let .thought(_, text)? = entries.compactMap(\.activity).first?.steps.first else { return nil }
                return text
            }
            var upstream = MessageListView.InlineStepsUpstream()
            let emptyFlush = upstream.flush(now: 0) == nil
            let first = snapshot()
            let shownFirst = upstream.receive(first, now: 10)
            #expect(emptyFlush && first.entries.compactMap(\.activity).first?.isRunning == true && thoughtText(shownFirst.entries) == "First")

            thought.update(\.reasoningContent, to: "First, then")
            let held = upstream.receive(snapshot(), now: 10 + interval / 2)
            #expect(thoughtText(held.entries) == "First" && held.wait != nil)

            thought.update(\.reasoningContent, to: "First, then more")
            let flushedResult = upstream.flush(now: 10 + interval + 0.01)
            let flushed = try #require(flushedResult)
            #expect(thoughtText(flushed.entries) == "First, then" && flushed.wait == nil && flushed.snapshot.scrolling && flushed.snapshot.isLoading == "Loading" && flushed.entries == flushed.snapshot.entries)
            #expect(thoughtText(upstream.receive(snapshot(), now: 10 + 2 * interval + 0.02).entries) == "First, then more")

            upstream.clear()
            let afterClear = upstream.flush(now: 20) == nil
            _ = upstream.receive(snapshot(), now: 30)
            upstream.reset()
            let afterReset = upstream.flush(now: 31) == nil
            #expect(afterClear && afterReset)
        }

        let p120 = String(repeating: "word ", count: 120)
        var text = (0 ..< 6).map { "\(p120)\($0)" }.joined(separator: "\n\n")
        let pieces = ActivityStepText.pieces(of: text)
        #expect(pieces.count > 1 && pieces.joined(separator: "\n") == text && pieces.dropFirst().allSatisfy { $0.hasPrefix("\n") })
        text += "\n\nmore and more"
        let grown = ActivityStepText.pieces(of: text)
        #expect(Array(grown.prefix(pieces.count - 1)) == Array(pieces.dropLast()) && grown.joined(separator: "\n") == text && ActivityStepText.pieces(of: "short\n\ntext") == ["short\n\ntext"])

        typealias Step = MessageListView.ActivitySummary.InlineStep
        let p250 = String(repeating: "word ", count: 250)
        let old = ActivityStepText.pieces(of: [Step(id: "Thought.1", kind: .thought, text: p250 + "0")])
        let new = ActivityStepText.pieces(of: [Step(id: "Thought.1", kind: .thought, text: p250 + "0\n\nmore"), Step(id: "Tool.2", kind: .call, text: "Find the dates")])
        let change = ActivityStepText.Change(from: old, to: new)
        let gone = ActivityStepText.Change(from: new, to: [])
        #expect(old.map(\.key) == ["Thought.1#0"] && new.map(\.key) == ["Thought.1#0", "Thought.1#1", "Tool.2#0"] && new.map(\.wraps) == [true, true, false])
        #expect(change.continued == ["Thought.1#1"] && change.arrived == ["Tool.2#0"] && change.departed.isEmpty && ActivityStepText.Change(from: new, to: new) == ActivityStepText.Change(from: [], to: []))
        #expect(gone.departed == Set(new.map(\.key)) && gone.arrived.isEmpty && gone.continued.isEmpty)
    }

    @Test
    func `step animation gating and fade transitions respect window, summary identity, and Reduce Motion`() throws {
        #expect(ActivitySummaryView.animatesSteps(isSameSummary: true, isInWindow: true, reduceMotion: false))
        #expect(!ActivitySummaryView.animatesSteps(isSameSummary: true, isInWindow: true, reduceMotion: true))
        #expect(!ActivitySummaryView.animatesSteps(isSameSummary: false, isInWindow: true, reduceMotion: false))
        #expect(!ActivitySummaryView.animatesSteps(isSameSummary: true, isInWindow: false, reduceMotion: false))
        #expect(MessageBannerView.textFadeDuration == 0.2 && ChatMarkdownView.reveal.duration == ChatMarkdownView.revealDuration)

        guard !UIAccessibility.isReduceMotionEnabled else { return }
        try withWindow(size: CGSize(width: 400, height: 800)) { _, root in
            let first = "00000000-0000-0000-0000-000000000001"
            let second = "00000000-0000-0000-0000-000000000002"
            var summary = MessageListView.ActivitySummary(startingWith: first)
            summary.showsSteps = true
            summary.isRunning = true
            summary.steps = [.thought(first, text: "Look the dates up")]

            let row = ActivitySummaryView(frame: CGRect(x: 0, y: 0, width: 390, height: 400))
            row.theme = MessageListView().theme
            root.view.addSubview(row)
            @MainActor func fade(_ v: UIView) -> CATransition? { v.layer.animation(forKey: kCATransition) as? CATransition }
            @MainActor func render(_ s: MessageListView.ActivitySummary) {
                row.show(s)
                row.layoutIfNeeded()
            }

            render(summary)
            let thought = try #require(stepLabels(in: row).first { !$0.isHidden } as? LTXAnimatableLabel)
            #expect(fade(thought) == nil && !thought.isAnimating)

            summary.steps = [.thought(first, text: "Look the dates up first.\n\nThen compare."), .tool(second, status: .init(name: "Fetch Page", state: 0, message: ""))]
            render(summary)
            let call = try #require(stepLabels(in: row).first { !$0.isHidden && $0 is UILabel })
            #expect(thought.isAnimating && fade(thought) == nil && stepText(thought) == "Look the dates up first.\n\nThen compare.")
            #expect(fade(call)?.type == .fade && fade(call)?.duration == MessageBannerView.textFadeDuration)
            #expect(abs(call.frame.minY - (stepPlace(of: thought, font: row.theme.fonts.footnote).maxY + ActivitySummaryView.bannerSpacing)) < 0.01)

            summary.showsSteps = false
            render(summary)
            #expect(stepLabels(in: row).allSatisfy(\.isHidden) && !thought.isAnimating)
            #expect(fade(thought)?.duration == MessageBannerView.textFadeDuration && fade(call)?.duration == MessageBannerView.textFadeDuration)

            row.prepareForReuse()
            var other = MessageListView.ActivitySummary(startingWith: second)
            other.showsSteps = true
            other.steps = [.thought(second, text: "One more page.")]
            render(other)
            let shown = stepLabels(in: row).filter { !$0.isHidden }
            #expect(shown.count == 1 && shown.allSatisfy { fade($0) == nil })
        }
    }

    private func stepLabels(in row: ActivitySummaryView) -> [UIView] {
        row.contentView.subviews.filter { !($0 is ThinkingStatusLabel) && ($0 is UILabel || $0 is LTXAnimatableLabel) }.sorted { $0.frame.minY < $1.frame.minY }
    }

    private func stepPlace(of label: UIView, font: UIFont) -> CGRect {
        label.frame.offsetBy(dx: 0, dy: -(label is LTXAnimatableLabel ? ActivityStepText.thoughtSetting(for: font).drop : 0))
    }

    private func stepText(_ label: UIView) -> String { (label as? UILabel)?.text ?? (label as? LTXAnimatableLabel)?.attributedText.string ?? "" }

    private func withTurn(running: Bool, _ body: @MainActor (ConversationSession, (finishedCall: Message.ID, runningCall: Message.ID)) async throws -> Void) async throws {
        try await withTemporarySession { session in
            session.addUser("When is it?")
            session.addAssistant(placeholderDoc, reasoning: "  Look the dates up first.\n\nThen compare.\n", duration: 3, placeholder: true)
            let finished = session.addTool("Search Calendar", message: "Found 2.", request: ToolRequest(name: "search_calendar", args: #"{"query":"launch","reason":"Find the dates"}"#))
            session.addSearch(makeSearchStatus(queries: ["launch date"], results: 2, progress: 1))
            session.addAssistant(placeholderDoc, reasoning: "One more page.", duration: 2, placeholder: true)
            let call = session.addTool("Read Page", state: running ? 0 : 1, message: running ? "" : "Done.", request: ToolRequest(name: "read_page", args: #"{"url":"https://example.com/2","reason":"Read the second page"}"#))
            if !running { session.addAssistant("It is on Friday.") }
            try await body(session, (finished.objectId, call.objectId))
        }
    }
}

@Suite(.serialized)
@MainActor
struct MessageListActivitySummaryTests {
    @Test
    func `thoughts, tools, placeholders, and interruptions fold into summaries`() async throws {
        try await withTemporarySession { session in
            session.addUser("Plan a trip")
            session.addAssistant(String(localized: "Empty message."), reasoning: "Check campgrounds first.", duration: 6)
            session.addTool("Search Campgrounds", message: "Found 4.")
            session.addAssistant("Here is the plan.", reasoning: "Write the plan.", duration: 5)
            let entries = session.nonHintEntries()
            let summary = try #require(entries[1].activity)
            #expect(entries.count == 3 && entries[0].isUser && summary.steps.count == 3 && summary.tools == 1 && summary.seconds == 11 && !summary.isRunning)
            #expect(summary.title == String(localized: "Thought for \(11) seconds and called 1 tool") && entries[2].aiReply?.content == "Here is the plan.")
        }
        try await withTemporarySession { session in
            session.addUser("Any jailbreak news?")
            session.addAssistant(placeholderDoc, reasoning: "Search first.", duration: 3, placeholder: true)
            for name in ["Search", "Read Page"] { session.addTool(name) }
            session.addAssistant("Here is the news.", reasoning: "Summarize.", duration: 2)
            let entries = session.entriesWithoutDates()
            let summary = try #require(entries[1].activity)
            #expect(entries.count == 3 && entries[0].isUser && summary.steps.count == 4 && summary.tools == 2)
            #expect(summary.title == String(localized: "Thought for \(5) seconds and called \(2) tools") && entries[2].aiReply?.content == "Here is the news.")
        }
        try await withTemporarySession { session in
            session.addUser("Prove it")
            session.addAssistant(reasoning: "Let n be…", duration: 4)
            session.finalizeInterruptedReasoning()
            session.appendNewMessage(role: .hint) { $0.update(\.document, to: "Cancelled.") }
            let entries = session.entriesWithoutDates()
            let summary = try #require(entries[1].activity)
            #expect(entries.count == 3 && entries[0].isUser && entries[2].isHint && !summary.isRunning && summary.title == String(localized: "Thought for \(4) seconds"))
        }
        try await withTemporarySession { session in
            session.addUser("Hmm")
            let thought = session.addAssistant(placeholderDoc, reasoning: "Nothing to add.", duration: 2)
            let entries = session.entriesWithoutDates()
            let summary = try #require(entries[1].activity)
            #expect(entries.count == 2 && entries[0].isUser && !summary.isRunning && summary.steps == [.thought(thought.objectId, text: "Nothing to add.")] && summary.title == String(localized: "Thought for \(2) seconds"))
        }
        try await withTemporarySession { session in
            let saved = ["思考已完成，但没有输出任何内容。", "Thinking finished without output any content.", "Leere Nachricht.", "空消息。"]
            session.addUser("Look it up")
            for placeholder in saved {
                session.addAssistant(placeholder, reasoning: "Thinking.", duration: 1)
                session.addTool("Search")
            }
            let entries = session.entriesWithoutDates()
            let summary = try #require(entries[1].activity)
            #expect(entries.count == 2 && entries[0].isUser && summary.steps.count == saved.count * 2 && summary.title == String(localized: "Thought for \(4) seconds and called \(4) tools"))
        }
        try await withTemporarySession { session in
            session.addUser("Say it")
            session.addAssistant("Empty message.")
            let entries = session.entriesWithoutDates()
            #expect(entries.count == 2 && entries.last?.aiReply?.content == "Empty message.")
        }
    }

    @Test
    func `running summary keeps tool name or newest call reason until thought text or reply`() async throws {
        try await withTemporarySession { session in
            session.addUser("Look it up")
            let call = session.addTool("Search", state: 0, message: "")
            let running = session.activitySummaries(isExecuting: true)
            #expect(running.count == 1 && running.first?.isRunning == true && running.first?.title == String(localized: "Executing tool…") && running.first?.banner == "Search")
            call.update(\.toolStatus, to: .init(name: "Search", state: 1, message: "Found 4."))
            let done = session.activitySummaries(isExecuting: true)
            #expect(done.count == 1 && done.first?.isRunning == true && done.first?.title == String(localized: "Thinking…") && done.first?.banner == "Search")
        }
        try await withTemporarySession { session in
            session.addUser("When is it?")
            let first = session.addTool("Search Calendar", state: 0, message: "", request: ToolRequest(name: "search_calendar", args: #"{"query":"launch","reason":"Find the dates"}"#))
            let listView = MessageListView()
            listView.session = session
            @MainActor func summary(isExecuting: Bool = true) -> MessageListView.ActivitySummary? { listView.entries(from: session.messages, isExecuting: isExecuting).compactMap(\.activity).last }

            #expect(summary()?.title == String(localized: "Executing tool…") && summary()?.banner == "Find the dates")
            first.update(\.toolStatus, to: .init(name: "Search Calendar", state: 1, message: "Found 2."))
            #expect(summary()?.title == String(localized: "Thinking…") && summary()?.reasons[first.objectId] == "Find the dates" && summary()?.banner == "Find the dates")
            let font = UIFont.preferredFont(forTextStyle: .body)
            let current = try #require(summary())
            #expect(ActivitySummaryView.height(for: current, font: font, stepFont: .preferredFont(forTextStyle: .footnote), width: 320) == ActivitySummaryView.headerHeight(font: font) + ActivitySummaryView.bannerSpacing + MessageBannerView.height)

            let round = session.addAssistant()
            #expect(summary()?.banner == "Find the dates")
            round.update(\.reasoningContent, to: "One more page.")
            #expect(summary()?.banner == nil && summary()?.title == String(localized: "Thinking…"))

            let second = session.addTool("Read Page", state: 0, message: "", request: ToolRequest(name: "read_page", args: #"{"url":"https://example.com/2","reason":"Read the second page"}"#))
            #expect(summary()?.banner == "Read the second page")
            second.update(\.toolStatus, to: .init(name: "Read Page", state: 1, message: "Done."))
            #expect(summary()?.banner == "Read the second page" && summary()?.reasons[first.objectId] == nil && summary(isExecuting: false)?.banner == nil)

            session.addAssistant("It is on Friday.")
            let ended = listView.entries(from: session.messages, isExecuting: true).compactMap(\.activity)
            #expect(ended.count == 1 && ended.allSatisfy { !$0.isRunning && $0.banner == nil })
        }

        var summary = MessageListView.ActivitySummary(startingWith: "thought")
        summary.steps = [.thought("thought", text: "Look it up."), .tool("call", status: .init(name: "Search", state: 1, message: "Done."))]
        summary.reasons = ["call": "Find the dates"]
        #expect(summary.banner == nil)
        summary.isRunning = true
        #expect(summary.banner == "Find the dates")
        summary.steps.append(.thought("empty", text: " \n"))
        #expect(summary.banner == "Find the dates")
        summary.steps.append(.thought("next", text: "Now compare."))
        #expect(summary.banner == nil)
        summary.steps.removeLast(2)
        summary.showsSteps = true
        #expect(summary.banner == nil)
    }

    @Test
    func `web searches fold, preserve trace detail, handle interruption, and stream progress`() async throws {
        try await withTemporarySession { session in
            session.addUser("Any Apple news today?")
            for (index, (thought, duration)) in [("Search first.", 6.0), ("Nothing, try again.", 2.0)].enumerated() {
                session.addAssistant(placeholderDoc, reasoning: thought, duration: duration, placeholder: true)
                session.addSearch(makeSearchStatus(queries: ["query \(index)"], progress: 1))
            }
            session.addAssistant("Here is the news.", reasoning: "Answer from what I know.", duration: 75)
            let entries = session.entriesWithoutDates()
            let summary = try #require(entries[1].activity)
            #expect(entries.count == 3 && entries[0].isUser && summary.steps.count == 5 && summary.tools == 2 && summary.seconds == 83)
            #expect(summary.title == String(localized: "Thought for \(83) seconds and called \(2) tools") && entries[2].aiReply?.content == "Here is the news.")
        }
        try await withTemporarySession { session in
            session.addUser("Any Apple news today?")
            session.addAssistant()
            session.addSearch(makeSearchStatus(queries: ["apple"], progress: 1, sources: 2))
            session.addAssistant("Here is the news.")
            let entries = session.entriesWithoutDates()
            let summary = try #require(entries[1].activity)
            #expect(entries.count == 3 && entries[0].isUser && entries[2].aiReply != nil && summary.steps.count == 1 && !summary.hasThoughts && summary.title == String(localized: "Called 1 tool"))
        }
        try await withTemporarySession { session in
            session.addUser("Compare the two")
            let searched = makeSearchStatus(queries: ["first", "second"], progress: 1, sources: 1)
            let finished = session.addSearch(searched)
            session.addAssistant("They differ.")
            session.addUser("And now?")
            let unfinished = makeSearchStatus(queries: ["third"], progress: 0.4)
            let cutOff = session.addSearch(unfinished)
            session.addUser("Hello?")

            let summaries = session.activitySummaries(isExecuting: true)
            #expect(summaries.count == 2 && summaries.allSatisfy { !$0.isRunning } && summaries.last?.title == String(localized: "Called 1 tool"))
            #expect(summaries.first?.steps == [.webSearch(finished.objectId, status: searched, isInterrupted: false)] && summaries.last?.steps == [.webSearch(cutOff.objectId, status: unfinished, isInterrupted: true)])
            let row = try #require(summaries.last?.steps.first.map { TraceStep($0, arguments: nil) })
            #expect(row.subtitle.hasPrefix("third") && row.subtitle.hasSuffix(String(localized: "Tool call was interrupted.")) && row.search?.sources.isEmpty == true)
        }
        try await withTemporarySession { session in
            session.addUser("Any Apple news today?")
            let status = makeSearchStatus(queries: ["apple news"], progress: 1, sources: 3)
            session.addSearch(status)
            let entries = session.entriesWithoutDates()
            let row = try #require(entries[1].activity?.steps.first.map { TraceStep($0, arguments: nil) })
            let browsed = String(localized: "Browsed \(3) website(s)")
            #expect(entries.count == 2 && row.title == String(localized: "Web Search") && row.subtitle == "apple news: \(browsed)" && row.hasDetail && row.body == nil)
            #expect(row.search == TraceSearch(queries: ["apple news"], status: browsed, sources: status.searchResults) && row.search?.sources.map(\.url.host) == ["0.example.com", "1.example.com", "2.example.com"])
        }

        let emptyRow = TraceStep(.webSearch("id", status: makeSearchStatus(progress: 1), isInterrupted: false), arguments: nil)
        #expect(!emptyRow.hasDetail && emptyRow.subtitle == String(localized: "Search completed with no results"))

        try await withTemporarySession { session in
            session.addUser("Any Apple news today?")
            var status = makeSearchStatus(queries: ["apple"], progress: 0.1)
            let search = session.addSearch(status)
            let listView = MessageListView()
            listView.session = session
            @MainActor func runningSummary() -> MessageListView.ActivitySummary? { listView.entries(from: session.messages, isExecuting: true).compactMap(\.activity).first }

            #expect(runningSummary()?.title == String(localized: "Executing tool…") && runningSummary()?.banner == String(localized: "Browsing \("apple")") + "...")
            if case let .webSearch(_, _, isInterrupted)? = runningSummary()?.steps.first { #expect(!isInterrupted) } else { Issue.record("expected a search step") }
            status.numberOfWebsites = 7
            search.assign(\.webSearchStatus, to: status)
            #expect(runningSummary()?.banner == String(localized: "Searched \(7) website(s), fetching them") + "...")
            status.proccessProgress = 1
            search.assign(\.webSearchStatus, to: status)
            #expect(runningSummary()?.title == String(localized: "Thinking…") && runningSummary()?.banner == String(localized: "Search completed with no results"))
            session.addAssistant(reasoning: "Nothing found.")
            #expect(runningSummary()?.banner == nil)
        }
    }
}

@Suite(.serialized)
@MainActor
struct ActivityStepTypesettingTests {
    private static let samples: [(name: String, text: String)] = [
        ("english", "The user is asking when the launch happened. I should look the dates up first, compare the two sources, and only then answer, because the earlier answer mixed up the announcement with the release itself."),
        ("chinese", "用户想知道发布会的具体日期。我需要先查找相关资料，对比两个来源的说法，然后再给出答案，因为之前的回答把公布时间和正式发售时间混淆了。"),
        ("mixed", "先用 web_search 查一下 iPhone 17 Pro 的发布日期 (2025 年 9 月)，然后 compare the two results 并确认 time zone 是否为 UTC+8，最后再回答用户。"),
        ("paragraphs", "The user greeted me, so there is nothing to look up and I can answer properly.\n\nI should respond first with a short greeting, then ask what they would like help with today.\n\n再用中文补充一句，方便用户继续提问。"),
        ("short", "One more page."),
    ]

    private func makeLabel(_ text: String, font: UIFont) -> UILabel {
        let label = UILabel()
        label.font = font
        label.textColor = .secondaryLabel
        label.numberOfLines = 0
        label.lineBreakMode = .byWordWrapping
        label.text = text
        return label
    }

    @Test
    func `a thought is set as tall, in as many lines and in the same places as before`() {
        let fonts = [MessageListView().theme.fonts.footnote, UIFont.preferredFont(forTextStyle: .footnote, compatibleWith: UITraitCollection(preferredContentSizeCategory: .extraExtraLarge))]
        for font in fonts {
            for sample in Self.samples {
                for width: CGFloat in [320, 358] {
                    let fitting = CGSize(width: width, height: .greatestFiniteMagnitude)
                    let old = makeLabel(sample.text, font: font)
                    let oldHeight = ceil(old.sizeThatFits(fitting).height)
                    old.frame = CGRect(x: 0, y: 0, width: width, height: oldHeight)
                    old.layoutIfNeeded()

                    let new = ActivityStepText.makeThoughtLabel()
                    new.attributedText = ActivityStepText.thoughtText(sample.text, font: font)
                    let newHeight = ActivityStepText.height(of: sample.text, wraps: true, font: font, width: width)
                    let drop = ActivityStepText.thoughtSetting(for: font).drop
                    new.frame = CGRect(x: 0, y: drop, width: width, height: newHeight)
                    new.layoutIfNeeded()
                    let place = UIView(frame: CGRect(x: 0, y: 0, width: width, height: newHeight + 1))
                    place.addSubview(new)

                    let probe = makeLabel("A", font: font)
                    let oneLine = probe.sizeThatFits(fitting).height
                    probe.text = "A\nA"
                    let oldLines = Int(((old.sizeThatFits(fitting).height - oneLine) / (probe.sizeThatFits(fitting).height - oneLine)).rounded()) + 1
                    let lines = new.layoutLines.map { new.viewRect(fromLayoutRect: $0.rect).offsetBy(dx: 0, dy: drop) }
                    #expect(abs(newHeight - oldHeight) <= 1 && lines.count == oldLines, "\(font.pointSize)pt \(sample.name) at \(width)")

                    let canvas = CGSize(width: width, height: max(oldHeight, newHeight) + 1)
                    let oldInk = Ink(of: old, canvas: canvas)
                    let newInk = Ink(of: place, canvas: canvas)
                    #expect(oldInk.total > 0 && newInk.total > 0)
                    for (index, line) in lines.enumerated() {
                        let was = oldInk.extent(fromY: line.minY, toY: line.maxY)
                        let now = newInk.extent(fromY: line.minY, toY: line.maxY)
                        guard let was, let now else {
                            #expect(was == nil && now == nil, "\(font.pointSize)pt \(sample.name) at \(width), line \(index)")
                            continue
                        }
                        #expect(abs(was.minY - now.minY) <= 0.5 && abs(was.maxY - now.maxY) <= 0.5 && abs(was.minX - now.minX) <= 1 && abs(was.maxX - now.maxX) <= 1, "\(font.pointSize)pt \(sample.name) at \(width), line \(index)")
                    }
                    #expect(abs(Double(oldInk.total) - Double(newInk.total)) <= Double(oldInk.total) * 0.03 && abs(Int(oldInk.peak) - Int(newInk.peak)) <= 2, "\(font.pointSize)pt \(sample.name) at \(width)")
                }
            }
        }
    }
}

@Suite
@MainActor
struct HintMessageViewTests {
    @Test
    func `hint rows wrap long text and keep a short hint on one line at the same height`() throws {
        let theme = MessageListView().theme
        let font = theme.fonts.footnote
        let oneLine = ceil(font.lineHeight + 16)
        func contentWidth(_ listWidth: CGFloat) -> CGFloat { listWidth - MessageListView.listRowInsets(for: listWidth).horizontal }
        let phone = contentWidth(390)

        #expect(HintMessageView.height(for: "This conversation is based on the template: Travel.", font: font, width: phone) == oneLine)
        #expect(HintMessageView.height(for: "", font: font, width: phone) == oneLine)

        for text in ["Some messages have been removed to fit the model context length.", "Inference cache reset: earlier messages were left out to fit the context length."] {
            let height = HintMessageView.height(for: text, font: font, width: phone)
            #expect(Int(((height - 16) / font.lineHeight).rounded(.down)) >= 2, "\(text) should wrap at an iPhone width")

            let row = HintMessageView(frame: CGRect(x: 0, y: 0, width: 390, height: height + MessageListView.listRowInsets(for: 390).bottom))
            row.theme = theme
            row.text = text
            row.layoutIfNeeded()
            let label = try #require(row.contentView.subviews.compactMap { $0 as? UILabel }.first)
            #expect(label.numberOfLines == 0 && label.textAlignment == .center && label.font == font)
            #expect(label.frame.minY == 8 && label.sizeThatFits(CGSize(width: label.bounds.width, height: .greatestFiniteMagnitude)).height <= label.bounds.height)

            #expect(HintMessageView.height(for: text, font: font, width: contentWidth(1200)) == oneLine, "a wide window fits it on one line")
        }
    }
}

@MainActor
private struct Ink {
    static let scale: CGFloat = 4
    let width: Int
    let height: Int
    private let alpha: [UInt8]

    init(of view: UIView, canvas: CGSize) {
        let width = Int((canvas.width * Self.scale).rounded(.up))
        let height = Int((canvas.height * Self.scale).rounded(.up))
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        pixels.withUnsafeMutableBytes { buffer in
            guard let ctx = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
            ctx.translateBy(x: 0, y: CGFloat(height))
            ctx.scaleBy(x: Self.scale, y: -Self.scale)
            UIGraphicsPushContext(ctx)
            view.layer.render(in: ctx)
            UIGraphicsPopContext()
        }
        alpha = stride(from: 3, to: pixels.count, by: 4).map { pixels[$0] }
        self.width = width
        self.height = height
    }

    var total: Int { alpha.reduce(0) { $0 + Int($1) } }
    var peak: UInt8 { alpha.max() ?? 0 }

    func extent(fromY top: CGFloat, toY bottom: CGFloat) -> CGRect? {
        let firstRow = max(0, Int((top * Self.scale).rounded()))
        let lastRow = min(height, Int((bottom * Self.scale).rounded()))
        var minX = Int.max, maxX = Int.min, minY = Int.max, maxY = Int.min
        for row in firstRow ..< max(firstRow, lastRow) {
            for col in 0 ..< width where alpha[row * width + col] > 24 {
                minX = min(minX, col)
                maxX = max(maxX, col)
                minY = min(minY, row)
                maxY = max(maxY, row)
            }
        }
        guard minX <= maxX else { return nil }
        return CGRect(x: CGFloat(minX) / Self.scale, y: CGFloat(minY) / Self.scale, width: CGFloat(maxX - minX + 1) / Self.scale, height: CGFloat(maxY - minY + 1) / Self.scale)
    }
}
