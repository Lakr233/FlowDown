import Foundation
import Storage
import UIKit

extension MessageListView {
    enum Entry: Identifiable, Hashable {
        case userContent(Message.ID, MessageRepresentation, Attachments)
        case activity(ActivitySummary)
        case toolAttachments(Message.ID, Attachments)
        case aiContent(Message.ID, MessageRepresentation, Attachments)
        case error(Message.ID, MessageRepresentation, String)
        /// The button of a turn that shows no reply to put it below.
        case previousVersions(Message.ID, count: Int)
        case hint(String, String)
        case activityReporting(String)

        var id: String {
            switch self {
            case let .userContent(_, message, _): "UserContent.\(message.id)"
            case let .activity(summary): summary.id
            case let .toolAttachments(id, _): "ToolAttachments.\(id)"
            case let .aiContent(_, message, _): "AiContent.\(message.id)"
            case let .error(_, message, _): "Error.\(message.id)"
            case let .previousVersions(id, _): "PreviousVersions.\(id)"
            case let .hint(id, _): "Hint.\(id)"
            case .activityReporting: "ActivityReporting"
            }
        }
    }

    struct MessageRepresentation: Identifiable, Hashable {
        var id: Message.ID
        var createAt: Date
        var role: Message.Role
        var content: String
        var isStreaming = false
        var previousVersionCount = 0
        /// Shown instead of the text of an error.
        var notice: SubscriptionNotice?
        init(from message: Message) {
            id = message.objectId
            createAt = message.creation
            role = message.role
            content = message.document.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    struct Attachments: Identifiable, Hashable {
        typealias Item = AttachmentsBar.Item
        var items: [Item]
        var id: String { items.map(\.id.uuidString).joined() }
    }

    static let emptyReplyPlaceholders: Set<String> = {
        let keys = ["Empty message.", "Thinking finished without output any content."]
        let bundles = [Bundle.main] + Bundle.main.localizations.compactMap {
            Bundle.main.path(forResource: $0, ofType: "lproj").flatMap(Bundle.init(path:))
        }
        return Set(keys + bundles.flatMap { bundle in keys.map { bundle.localizedString(forKey: $0, value: $0, table: nil) } })
    }()

    private func isEmptyReplyPlaceholder(_ content: String, of message: Message) -> Bool {
        session.documentIsPlaceholder(message) || Self.emptyReplyPlaceholders.contains(content)
    }

    func entries(from messages: [Message], isExecuting: Bool, showsSteps: Bool = false) -> [Entry] {
        let streamingMessageID = isExecuting
            ? messages.last(where: { $0.role == .assistant && !session.isPreExecutionMessage($0.objectId) })?.objectId
            : nil
        var entries: [Entry] = []
        var latestDay: Date?
        let dateFormatter = DateFormatter().with { $0.dateFormat = "yyyy-MM-dd HH:mm" }

        func checkAddDateHint(_ date: Date) {
            guard latestDay.map({ !Calendar.current.isDate(date, inSameDayAs: $0) }) ?? true else { return }
            latestDay = date
            let hint = dateFormatter.string(from: date)
            entries.append(.hint("date.\(hint.prefix(10))", hint))
        }

        var summary: ActivitySummary?
        var summaryStartMessageID: Message.ID?
        var newestCall: Message?
        var pendingToolAttachments: [(Message.ID, [Attachments.Item])] = []
        // The files the model wrote for the user in this turn: they show below its answer, not above it.
        var writtenFiles: [(Message.ID, [Attachments.Item])] = []
        func attachmentItems(for messageID: Message.ID) -> [Attachments.Item] {
            session.attachments(for: messageID).compactMap { UUID(uuidString: $0.id) != nil ? $0.editorAttachment : nil }
        }
        func decodeReason(for message: Message) -> String? {
            toolReasons.reason(for: message) { session.decodeToolRequestFromToolMessage($0)?.args }
        }
        func fold(_ step: ActivitySummary.Step, of message: Message, thinkingDuration: TimeInterval = 0) {
            if summary == nil {
                checkAddDateHint(message.creation)
                var created = ActivitySummary(startingWith: message.objectId)
                created.showsSteps = showsSteps
                summary = created
                summaryStartMessageID = message.objectId
            }
            summary?.steps.append(step)
            summary?.thinkingDuration += thinkingDuration
        }
        func endSummary() {
            if var finished = summary {
                if !finished.isRunning { finished.settleSearches() }
                entries.append(.activity(finished))
                summary = nil
                summaryStartMessageID = nil
                newestCall = nil
            }
            for (id, items) in pendingToolAttachments {
                entries.append(.toolAttachments(id, .init(items: items)))
            }
            pendingToolAttachments.removeAll()
        }
        func keepToolAttachments(of message: Message) {
            let items = attachmentItems(for: message.objectId)
            guard !items.isEmpty else { return }
            if items.contains(where: { $0.type == .text }) {
                writtenFiles.append((message.objectId, items))
            } else {
                pendingToolAttachments.append((message.objectId, items))
            }
        }
        /// Above the hints a turn ends with, such as the one a stop leaves.
        func endTurn(flushingWrittenFiles: Bool) {
            endSummary()
            let toFlush = flushingWrittenFiles
                ? writtenFiles
                : writtenFiles.filter { session.isPreExecutionMessage($0.0) }
            writtenFiles.removeAll()
            guard !toFlush.isEmpty else { return }
            var end = entries.count
            while end > 0, case let .hint(id, _) = entries[end - 1], id.hasPrefix("message.") { end -= 1 }
            entries.insert(contentsOf: toFlush.map { .toolAttachments($0, .init(items: $1)) }, at: end)
        }
        // Where the turn ends, as below a reply.
        var turnVersions: (Message.ID, count: Int)?
        var hasUserMessage = false
        func noteVersions(of message: Message) {
            let count = session.versionsHoldingMessages(of: message).count
            if count > 0 { turnVersions = (message.objectId, count) }
        }
        func endTurnVersions() {
            if let (id, count) = turnVersions { entries.append(.previousVersions(id, count: count)) }
            turnVersions = nil
        }

        for message in messages {
            switch message.role {
            case .user:
                if !session.isAttachmentHolder(message) {
                    endTurn(flushingWrittenFiles: true)
                    endTurnVersions()
                    noteVersions(of: message)
                    hasUserMessage = true
                } else {
                    endSummary()
                }
                let items = attachmentItems(for: message.objectId)
                if !items.isEmpty || !message.document.isEmpty {
                    checkAddDateHint(message.creation)
                    entries.append(.userContent(message.objectId, .init(from: message), .init(items: items)))
                }
                assert(message.reasoningContent.isEmpty)
            case .assistant:
                let reasoning = message.reasoningContent.trimmingCharacters(in: .whitespacesAndNewlines)
                var content = message.document.trimmingCharacters(in: .whitespacesAndNewlines)
                let items = attachmentItems(for: message.objectId)
                if (!reasoning.isEmpty || !items.isEmpty), isEmptyReplyPlaceholder(content, of: message) { content = "" }
                if !reasoning.isEmpty { fold(.thought(message.objectId, text: reasoning), of: message, thinkingDuration: message.thinkingDuration) }
                if !content.isEmpty || !items.isEmpty {
                    endSummary()
                    checkAddDateHint(message.creation)
                    var rep = MessageRepresentation(from: message)
                    rep.content = content
                    rep.isStreaming = message.objectId == streamingMessageID
                    rep.previousVersionCount = session.previousVersions(of: message).count
                    if !content.isEmpty, items.isEmpty, let description = ReplyErrorDocument.description(in: content, isStreaming: rep.isStreaming) {
                        rep.notice = session.subscriptionNotice(of: message)
                        entries.append(.error(message.objectId, rep, description))
                        noteVersions(of: message)
                    } else {
                        entries.append(.aiContent(message.objectId, rep, .init(items: items)))
                    }
                } else {
                    noteVersions(of: message)
                }
            case .webSearch:
                fold(.webSearch(message.objectId, status: message.webSearchStatus, isInterrupted: false), of: message)
                keepToolAttachments(of: message)
            case .hint:
                endSummary()
                checkAddDateHint(message.creation)
                entries.append(.hint("message.\(message.objectId)", message.document))
            case .compaction:
                endSummary()
                checkAddDateHint(message.creation)
                entries.append(.hint("compaction.\(message.objectId)", message.document))
            case .toolHint:
                fold(.tool(message.objectId, status: message.toolStatus), of: message)
                newestCall = message
                keepToolAttachments(of: message)
                if showsSteps {
                    if let reason = decodeReason(for: message) { summary?.reasons[message.objectId] = reason }
                } else if message.toolStatus.state == ToolCallState.running,
                          let args = session.decodeToolRequestFromToolMessage(message)?.args,
                          let reason = ModelToolReason.reason(in: args)
                {
                    summary?.reasons[message.objectId] = reason
                }
            default: break
            }
            // Only a turn whose message was deleted has them on such a row.
            if !hasUserMessage, message.role != .assistant { noteVersions(of: message) }
        }
        if isExecuting, !showsSteps, let call = newestCall, summary?.reasons[call.objectId] == nil, let reason = decodeReason(for: call) {
            summary?.reasons[call.objectId] = reason
        }
        let summaryIsRunning = isExecuting && !(summaryStartMessageID.map(session.isPreExecutionMessage) ?? false)
        summary?.isRunning = summaryIsRunning
        endTurn(flushingWrittenFiles: !isExecuting)
        if !isExecuting { endTurnVersions() }
        return entries
    }

    struct ActivitySummary: Identifiable, Hashable {
        enum Step: Hashable {
            case thought(Message.ID, text: String)
            case tool(Message.ID, status: Message.ToolStatus)
            case webSearch(Message.ID, status: Message.WebSearchStatus, isInterrupted: Bool)
            var id: String {
                switch self {
                case let .thought(messageID, _): "Thought.\(messageID)"
                case let .tool(messageID, status): "Tool.\(messageID).\(status.id)"
                case let .webSearch(messageID, _, _): "WebSearch.\(messageID)"
                }
            }
        }
        struct InlineStep: Hashable {
            enum Kind: Hashable { case thought, call }
            let id: String
            let kind: Kind
            let text: String
        }

        let id: String
        var steps: [Step] = []
        var thinkingDuration: TimeInterval = 0
        var isRunning = false
        var reasons: [Message.ID: String] = [:]
        var showsSteps = false
        init(startingWith messageID: Message.ID) { id = "Activity.\(messageID)" }

        var tools: Int { steps.count { if case .thought = $0 { false } else { true } } }
        var runningTools: Int {
            steps.count {
                switch $0 {
                case let .tool(_, status): status.state == 0
                case let .webSearch(_, status, _): status.isUnfinished
                case .thought: false
                }
            }
        }
        var hasThoughts: Bool { steps.contains { if case .thought = $0 { true } else { false } } }
        var seconds: Int {
            let value = Int(thinkingDuration.rounded())
            return hasThoughts ? max(1, value) : value
        }

        var banner: String? {
            guard isRunning, !showsSteps else { return nil }
            for step in steps.reversed() {
                switch step {
                case let .thought(_, text): if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return nil }
                case let .tool(messageID, status): return reasons[messageID] ?? status.name
                case let .webSearch(_, status, _): return status.statusText()
                }
            }
            return nil
        }

        var inlineSteps: [InlineStep] {
            guard showsSteps else { return [] }
            return steps.map { step in
                switch step {
                case let .thought(_, text): InlineStep(id: step.id, kind: .thought, text: text)
                case let .tool(messageID, status): InlineStep(id: "Tool.\(messageID)", kind: .call, text: (reasons[messageID] ?? status.name).singleLine)
                case let .webSearch(_, status, isInterrupted): InlineStep(id: step.id, kind: .call, text: status.traceLine(isInterrupted: isInterrupted).singleLine)
                }
            }
        }

        mutating func settleSearches() {
            steps = steps.map { step in
                guard case let .webSearch(messageID, status, _) = step, status.isUnfinished else { return step }
                return .webSearch(messageID, status: status, isInterrupted: true)
            }
        }

        var title: String {
            if isRunning {
                let running = runningTools
                guard running > 0 else { return String(localized: "Thinking…") }
                return running == 1 ? String(localized: "Executing tool…") : String(localized: "Executing \(running) tools…")
            }
            let seconds = seconds
            let tools = tools
            if seconds <= 0 { return tools == 1 ? String(localized: "Called 1 tool") : String(localized: "Called \(tools) tools") }
            if tools <= 0 { return seconds == 1 ? String(localized: "Thought for 1 second") : String(localized: "Thought for \(seconds) seconds") }
            if seconds == 1 {
                return tools == 1 ? String(localized: "Thought for 1 second and called 1 tool") : String(localized: "Thought for 1 second and called \(tools) tools")
            }
            return tools == 1 ? String(localized: "Thought for \(seconds) seconds and called 1 tool") : String(localized: "Thought for \(seconds) seconds and called \(tools) tools")
        }
    }

    final class ToolReasonCache: @unchecked Sendable {
        private let lock = NSLock()
        private var records: [Message.ID: (metadataSize: Int, reason: String?)] = [:]
        private let capacity = 512

        func reason(for message: Message, decode: (Message) -> String?) -> String? {
            let size = message.metadata?.count ?? 0
            if let record = lock.withLock({ records[message.objectId] }), record.metadataSize == size { return record.reason }
            let reason = decode(message).flatMap(ModelToolReason.reason(in:))
            lock.withLock {
                if records.count >= capacity { records.removeAll() }
                records[message.objectId] = (size, reason)
            }
            return reason
        }
    }

    struct InlineThoughtThrottle {
        static let interval: TimeInterval = 0.2
        private var shown: [String: (text: String, time: TimeInterval)] = [:]

        mutating func apply(to entries: inout [Entry], now: TimeInterval) -> TimeInterval? {
            var wait: TimeInterval?
            var seen: Set<String> = []
            for index in entries.indices {
                guard case var .activity(summary) = entries[index], summary.showsSteps, summary.isRunning else { continue }
                var held = false
                for stepIndex in summary.steps.indices {
                    let step = summary.steps[stepIndex]
                    guard case let .thought(messageID, text) = step else { continue }
                    seen.insert(step.id)
                    guard let last = shown[step.id], last.text != text else {
                        if shown[step.id] == nil { shown[step.id] = (text, now) }
                        continue
                    }
                    let elapsed = now - last.time
                    if elapsed < Self.interval, text.hasPrefix(last.text) {
                        summary.steps[stepIndex] = .thought(messageID, text: last.text)
                        held = true
                        wait = min(wait ?? (Self.interval - elapsed), Self.interval - elapsed)
                    } else {
                        shown[step.id] = (text, now)
                    }
                }
                if held { entries[index] = .activity(summary) }
            }
            shown = shown.filter { seen.contains($0.key) }
            return wait
        }
    }

    struct InlineStepsUpstream {
        struct Snapshot {
            let entries: [Entry]
            let scrolling: Bool
            let isLoading: String?
        }
        private var throttle = InlineThoughtThrottle()
        private(set) var last: Snapshot?

        mutating func receive(_ snapshot: Snapshot, now: TimeInterval) -> (entries: [Entry], wait: TimeInterval?) {
            last = snapshot
            var entries = snapshot.entries
            let wait = throttle.apply(to: &entries, now: now)
            return (entries, wait)
        }
        mutating func flush(now: TimeInterval) -> (snapshot: Snapshot, entries: [Entry], wait: TimeInterval?)? {
            guard let last else { return nil }
            let shown = receive(last, now: now)
            return (last, shown.entries, shown.wait)
        }
        mutating func clear() { last = nil }
        mutating func reset() { self = .init() }
    }
}

extension Message.WebSearchStatus {
    var isUnfinished: Bool { (0 ..< 1).contains(proccessProgress) }

    func traceLine(isInterrupted: Bool = false) -> String {
        let status = statusText(isInterrupted: isInterrupted)
        guard !queries.isEmpty else { return status }
        let queryList = ListFormatter.localizedString(byJoining: queries)
        return String(localized: "\(queryList): \(status)", comment: "A web search step on one line: its queries, then what the search is at or how it ended.")
    }

    func statusText(isInterrupted: Bool = false) -> String {
        if proccessProgress < 0 { return String(localized: "Failed to search") }
        if numberOfResults > 0 { return String(localized: "Browsed \(numberOfResults) website(s)") }
        if isInterrupted { return String(localized: "Tool call was interrupted.") }
        if proccessProgress >= 1 { return String(localized: "Search completed with no results") }
        if proccessProgress > 0, numberOfWebsites > 0 { return String(localized: "Searched \(numberOfWebsites) website(s), fetching them") + "..." }
        if queries.indices.contains(currentQuery) {
            let keyword = queries[currentQuery]
            return String(localized: "Browsing \(keyword)") + "..."
        }
        return String(localized: "Determining search keywords") + "..."
    }
}
