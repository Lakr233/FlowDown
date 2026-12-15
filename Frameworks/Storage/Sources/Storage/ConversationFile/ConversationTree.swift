import Foundation

/// The entry tree of one conversation file (mapping v2 section 5) and pi's projection of the active branch
/// (`buildSessionPath`, `buildContextEntries`, `buildSessionProjection` in pi's session-manager.ts), minus erased
/// entries (an erased assistant still brings its tool calls, see `keepsToolCalls`), plus the tool call/result pairing
/// FlowDown needs (Ato 5186 point 3).
public struct ConversationTree: Sendable {
    public let header: ConversationLine?
    /// Lines in file order.
    public let lines: [ConversationLine]
    public let entries: [ConversationEntry]
    /// The active leaf: the last entry in the canonical line order (`ConversationMerge.ordered`: a parent before its
    /// children, then by (timestamp, id)) that is neither a side entry nor erased. When every candidate is erased, the
    /// last entry that is not a side entry (deterministic; nothing on that branch is shown or sent). Worked out once,
    /// when the tree is built.
    ///
    /// Timestamps grow down a branch, so this is the latest (timestamp, id) entry, except that an entry written in the
    /// same millisecond as its parent comes after it whatever the ids: a reply never loses to the hint it hangs on.
    ///
    /// pi opens a file at its last line. That line is on this branch only when the file is in canonical order (as the
    /// converter and merging write it) and the newest entries are not erased on another branch. Two cases where it is
    /// not: a file appended to without sorting again, whose last line can be older than an entry above it; and a file
    /// whose latest retry was deleted (its erased line, or a title under it, is the last line: pi stops there, FlowDown
    /// at the reply before it). A writer that leaves the last line off this branch appends a `flowdown.select` under
    /// this leaf, so pi opens the file on the same branch (mapping v4).
    public let activeLeafId: String?
    private let indexById: [String: Int]
    private let childIndexes: [String: [Int]]

    public init(contents: ConversationFileContents) {
        header = contents.header
        var lines: [ConversationLine] = []
        var entries: [ConversationEntry] = []
        for line in contents.lines {
            guard let entry = try? line.entry() else { continue }
            lines.append(line)
            entries.append(entry)
        }
        self.lines = lines
        self.entries = entries
        var index: [String: Int] = [:]
        // pi's buildEntryIndex: a later line with the same id replaces an earlier one.
        for (position, entry) in entries.enumerated() { index[entry.id] = position }
        indexById = index
        var children: [String: [Int]] = [:]
        for (position, entry) in entries.enumerated() where index[entry.id] == position {
            if let parent = entry.parentId { children[parent, default: []].append(position) }
        }
        childIndexes = children
        activeLeafId = Self.activeLeaf(lines: lines, entries: entries, indexById: index)
    }

    public init(data: Data) { self.init(contents: .parse(data)) }

    public func entry(id: String) -> ConversationEntry? { indexById[id].map { entries[$0] } }
    public func line(id: String) -> ConversationLine? { indexById[id].map { lines[$0] } }
    public func children(of id: String) -> [ConversationEntry] { (childIndexes[id] ?? []).map { entries[$0] } }

    // MARK: Side Entries And Leaf

    /// Entries noted beside the branch: they hang at its end but never choose the branch or make a fork.
    public static func isSideEntry(_ entry: ConversationEntry) -> Bool {
        switch entry.body {
        case .sessionInfo, .label: true
        case let .custom(customType, _): customType == ConversationFileFormat.CustomType.meta
        default: false
        }
    }

    /// An erased assistant that still holds toolCall blocks. Deleting an assistant clears its text and reasoning only:
    /// its calls, and so their results, stay in the projection and the view, as pi reads the same line (`content`
    /// holds just the calls).
    public static func keepsToolCalls(_ entry: ConversationEntry) -> Bool {
        guard entry.isErased else { return false }
        switch entry.body {
        case let .message(.assistant(message)):
            return message.content.contains { block in
                if case .toolCall = block { return true }
                return false
            }
        case let .message(.unknown(raw)):
            return raw["role"]?.stringValue == "assistant" && (raw["content"]?.arrayValue ?? []).contains { $0["type"]?.stringValue == "toolCall" }
        default:
            return false
        }
    }

    /// Takes part in the projection and the view: not erased, or an erased assistant that keeps its tool calls.
    public static func isInContext(_ entry: ConversationEntry) -> Bool { !entry.isErased || keepsToolCalls(entry) }

    /// An assistant message (raw JSON) whose content is tool calls and nothing else: no text, no reasoning. Such a
    /// message is "hollow" where none of its calls is answered in its window (see `pairToolCalls`): it is then neither
    /// shown nor sent, and it makes no fork (`entriesWithLiveSubtree`). Two records end up like that after merging:
    /// the stand-in `<group>.call` of a device that never got the reply, once the results hang under the real reply;
    /// and an erased reply that a device took for a group's owner by position, if its version wins.
    static func isCallOnly(_ message: ConversationJSON) -> Bool {
        guard message["role"]?.stringValue == "assistant", let content = message["content"]?.arrayValue, !content.isEmpty else { return false }
        return content.allSatisfy { $0["type"]?.stringValue == "toolCall" }
    }

    static func timeKey(_ entry: ConversationEntry) -> ConversationMerge.SortKey {
        ConversationMerge.SortKey(time: ConversationTimestamp.milliseconds(of: entry.timestamp) ?? .min, id: Array(entry.id.utf8))
    }

    /// See `activeLeafId`.
    static func activeLeaf(lines: [ConversationLine], entries: [ConversationEntry], indexById: [String: Int]) -> String? {
        var lastErased: String?
        for line in ConversationMerge.ordered(lines).reversed() {
            guard let id = line.id, let position = indexById[id], !isSideEntry(entries[position]) else { continue }
            if !entries[position].isErased { return id }
            if lastErased == nil { lastErased = id }
        }
        return lastErased
    }

    /// Root first. Stops at a missing parent or a cycle.
    public func path(to leafId: String?) -> [ConversationEntry] {
        guard let leafId, var current = entry(id: leafId) else { return [] }
        var path = [current]
        var seen: Set<String> = [current.id]
        while let parent = current.parentId, let next = entry(id: parent), seen.insert(next.id).inserted {
            path.append(next)
            current = next
        }
        return path.reversed()
    }

    public var activePath: [ConversationEntry] { path(to: activeLeafId) }

    /// Entries on the path with two or more children that lead somewhere: a child counts unless it is a side entry, or
    /// it and everything below it (side entries aside) are erased or hollow.
    public func branchPoints(on path: [ConversationEntry]) -> [String] {
        let live = entriesWithLiveSubtree()
        return path.filter { entry in
            children(of: entry.id).filter { !Self.isSideEntry($0) && live.contains($0.id) }.count >= 2
        }.map(\.id)
    }

    /// Ids of the entries whose subtree (the entry included) holds an entry that is not erased, not a side entry and not
    /// a hollow assistant (`isHollow`).
    func entriesWithLiveSubtree() -> Set<String> {
        var live: Set<String> = []
        for (position, entry) in entries.enumerated() where indexById[entry.id] == position && !entry.isErased && !Self.isSideEntry(entry) && !isHollow(entry) {
            var current: ConversationEntry? = entry
            while let node = current, live.insert(node.id).inserted {
                current = node.parentId.flatMap { self.entry(id: $0) }
            }
        }
        return live
    }

    /// A call-only assistant (`isCallOnly`) in the context none of whose calls is answered below it, on any branch: no
    /// tool result in the context with one of its call ids comes after it before the next assistant in the context. The
    /// tree form of the hollow rule in `pairToolCalls`, for forks.
    func isHollow(_ entry: ConversationEntry) -> Bool {
        guard Self.isInContext(entry), let message = line(id: entry.id)?.json["message"], Self.isCallOnly(message) else { return false }
        let calls = Set((message["content"]?.arrayValue ?? []).compactMap { $0["id"]?.stringValue })
        var stack = children(of: entry.id)
        var seen: Set<String> = [entry.id]
        while let node = stack.popLast() {
            guard seen.insert(node.id).inserted else { continue }
            if Self.isInContext(node), let reply = line(id: node.id)?.json["message"] {
                let role = reply["role"]?.stringValue
                if role == "assistant" { continue }
                if role == "toolResult", let id = reply["toolCallId"]?.stringValue, calls.contains(id) { return false }
            }
            stack += children(of: node.id)
        }
        return true
    }

    /// The last (in file order) session_info name that is not erased.
    public var title: String? {
        for entry in entries.reversed() where !entry.isErased {
            if case let .sessionInfo(name) = entry.body { return name }
        }
        return nil
    }

    /// `flowdown.meta` fields, each taking its last written value.
    public var meta: [String: ConversationJSON] {
        var result: [String: ConversationJSON] = [:]
        for entry in entries where !entry.isErased {
            guard case let .custom(customType, data) = entry.body, customType == ConversationFileFormat.CustomType.meta,
                  let fields = data?.objectValue
            else { continue }
            for (key, value) in fields { result[key] = value }
        }
        return result
    }

    /// Migrated previous versions of a reply (`fd.versionOf`), oldest first.
    public func versions(of replyId: String) -> [ConversationEntry] {
        entries.filter { !$0.isErased && $0.message?.fd?.versionOf == replyId }
            .sorted { Self.timeKey($0) < Self.timeKey($1) }
    }

    // MARK: Projection

    public struct ProjectedEntry: Sendable {
        public let entry: ConversationEntry
        /// Model-visible messages as pi builds them (raw JSON, so unknown fields survive), after tool pairing.
        public let messages: [ConversationJSON]
    }

    public struct Projection: Sendable {
        public let leafId: String?
        public let entries: [ProjectedEntry]
        /// The same messages before tool pairing: pi's `buildSessionProjection` minus erased entries.
        public let unpairedMessages: [ConversationJSON]
        public let thinkingLevel: String
        public let model: (provider: String, modelId: String)?
        public let droppedToolCallIds: [String]
        public let droppedToolResultIds: [String]
        /// Hollow assistants left out (`isCallOnly`, none of their calls answered in their window). Their calls are not
        /// in `droppedToolCallIds`.
        public let hollowAssistantIds: [String]
        /// Compactions on the path that break a format rule (`ConversationTree.compactionProblem`); they are left out.
        public let invalidCompactionIds: [String]

        public var messages: [ConversationJSON] { entries.flatMap(\.messages) }
        public func agentMessages() -> [PIAgentMessage] {
            messages.compactMap { try? ConversationJSONCoding.decode(PIAgentMessage.self, from: $0) }
        }
    }

    public func projection() -> Projection { projection(leafId: activeLeafId) }

    public func projection(leafId: String?) -> Projection {
        let path = path(to: leafId)
        let settings = Self.contextSettings(path)
        let contextEntries = Self.contextEntries(path)
        let invalidCompactions = path.indices.filter { index in
            if case let .compaction(compaction) = path[index].body { return Self.compactionProblem(compaction, before: path[..<index]) != nil }
            return false
        }.map { path[$0].id }
        let edits = Self.latestEdits(contextEntries)
        var projected: [(entry: ConversationEntry, messages: [ConversationJSON])] = []
        for (index, entry) in contextEntries.enumerated() {
            var isOlderCompaction = false
            if case .compaction = entry.body, index > 0 { isOlderCompaction = true }
            projected.append((entry, isOlderCompaction ? [] : projectContextEntry(entry, edit: edits[entry.id])))
        }
        let unpaired = projected.flatMap(\.messages)
        let paired = Self.pairToolCalls(projected.map(\.messages))
        return Projection(
            leafId: leafId,
            entries: zip(projected, paired.messages).map { ProjectedEntry(entry: $0.0.entry, messages: $0.1) },
            unpairedMessages: unpaired,
            thinkingLevel: settings.thinkingLevel,
            model: settings.model,
            droppedToolCallIds: paired.droppedCalls,
            droppedToolResultIds: paired.droppedResults,
            hollowAssistantIds: paired.hollowGroups.map { projected[$0].entry.id },
            invalidCompactionIds: invalidCompactions,
        )
    }

    /// pi's `getSessionContextSettings`.
    static func contextSettings(_ path: [ConversationEntry]) -> (thinkingLevel: String, model: (provider: String, modelId: String)?) {
        var thinkingLevel = "off"
        var model: (provider: String, modelId: String)?
        for entry in path where !entry.isErased {
            switch entry.body {
            case let .thinkingLevelChange(level): thinkingLevel = level
            case let .modelChange(provider, modelId): model = (provider, modelId)
            case let .message(.assistant(message)): model = (message.provider, message.model)
            default: break
            }
        }
        return (thinkingLevel, model)
    }

    /// Why a compaction breaks the format, or nil. A compaction that does is not applied (no cut, no messages):
    /// - `systemMessage` is required: a compaction line without one does not decode as a compaction at all
    ///   (`ConversationCompaction`), so it is an unknown entry here;
    /// - `firstKeptEntryId` must not name a toolResult: the kept range would open with a result whose call was summarized
    ///   away (`ConversationFileWriter` refuses to write such a compaction).
    /// A `firstKeptEntryId` that is not on the path before the compaction keeps nothing before it, as in pi.
    /// - Parameter path: the entries on the path before the compaction.
    public static func compactionProblem(_ compaction: ConversationCompaction, before path: ArraySlice<ConversationEntry>) -> CompactionProblem? {
        guard let first = path.first(where: { $0.id == compaction.firstKeptEntryId }) else { return nil }
        if case .message(.toolResult) = first.body { return .firstKeptIsToolResult(first.id) }
        if case let .message(.unknown(raw)) = first.body, raw["role"]?.stringValue == "toolResult" { return .firstKeptIsToolResult(first.id) }
        return nil
    }

    public enum CompactionProblem: Error, Equatable, CustomStringConvertible {
        case firstKeptIsToolResult(String)

        public var description: String {
            switch self {
            case let .firstKeptIsToolResult(id): "the compaction keeps entries from the tool result \(id), whose call it summarizes away"
            }
        }
    }

    /// pi's `buildContextEntries` on the active path (the latest valid compaction), then erased entries removed except
    /// assistants that keep their tool calls (a compaction is never erased).
    static func contextEntries(_ path: [ConversationEntry]) -> [ConversationEntry] {
        var compactionIndex: Int?
        for (index, entry) in path.enumerated() where !entry.isErased {
            if case let .compaction(compaction) = entry.body, compactionProblem(compaction, before: path[..<index]) == nil { compactionIndex = index }
        }
        guard let compactionIndex, case let .compaction(compaction) = path[compactionIndex].body else {
            return path.filter(isInContext)
        }
        var result: [ConversationEntry] = [path[compactionIndex]]
        var foundFirstKept = false
        for entry in path[..<compactionIndex] {
            if entry.id == compaction.firstKeptEntryId { foundFirstKept = true }
            guard foundFirstKept else { continue }
            if case .message(.system) = entry.body { continue }
            if case let .message(.unknown(raw)) = entry.body, raw["role"]?.stringValue == "system" { continue }
            result.append(entry)
        }
        result.append(contentsOf: path[(compactionIndex + 1)...])
        return result.filter(isInContext)
    }

    /// pi's `latestEdits`: per target, the last `context_edit` among `entries`, erased edits skipped (in pi an erased
    /// edit targets itself, so it never shadows the target's earlier edit either).
    static func latestEdits(_ entries: [ConversationEntry]) -> [String: ConversationEntry] {
        var edits: [String: ConversationEntry] = [:]
        for entry in entries where !entry.isErased {
            if case let .contextEdit(targetId, _) = entry.body { edits[targetId] = entry }
        }
        return edits
    }

    /// An edit's `replacement.content` read from its own line, so unknown fields of known blocks survive as in pi. Nil
    /// for a `null` replacement.
    func replacementContent(of edit: ConversationEntry) -> ConversationJSON? {
        guard let replacement = line(id: edit.id)?.json["replacement"], replacement != .null else { return nil }
        return replacement["content"] ?? .null
    }

    /// pi's `projectContextEntry`: the entry's messages with its latest context edit applied.
    func projectContextEntry(_ entry: ConversationEntry, edit: ConversationEntry?) -> [ConversationJSON] {
        let messages = contextMessages(entry)
        guard let edit else { return messages }
        guard let replacement = replacementContent(of: edit) else { return [] }
        return messages.map { Self.applying(replacement, to: $0) }
    }

    /// pi's replacement rule: user, assistant, toolResult and custom messages take the replacement content; a string
    /// becomes one text block for assistant and toolResult.
    static func applying(_ replacement: ConversationJSON, to message: ConversationJSON) -> ConversationJSON {
        guard case var .object(fields) = message, let role = fields["role"]?.stringValue,
              ["user", "assistant", "toolResult", "custom"].contains(role)
        else { return message }
        if role == "assistant" || role == "toolResult", case let .string(text) = replacement {
            fields["content"] = .array([.object(["type": .string("text"), "text": .string(text)])])
        } else {
            fields["content"] = replacement
        }
        return .object(fields)
    }

    /// pi's `sessionEntryToContextMessages`, on the entry's raw JSON.
    func contextMessages(_ entry: ConversationEntry) -> [ConversationJSON] {
        guard let raw = line(id: entry.id)?.json.objectValue else { return [] }
        let timestamp: ConversationJSON = ConversationTimestamp.milliseconds(of: entry.timestamp).map(ConversationJSON.int) ?? .null
        typealias T = ConversationFileFormat.EntryType
        switch raw["type"]?.stringValue {
        case T.message:
            guard case var .object(message) = raw["message"] ?? .null else { return [] }
            let role = message["role"]?.stringValue
            let content = message["content"] ?? .null
            if role == "system", content == .null { message["content"] = .string("") }
            if ["user", "assistant", "toolResult"].contains(role ?? ""), content == .null { message["content"] = .array([]) }
            return [.object(message)]
        case T.customMessage:
            var message: [String: ConversationJSON] = [
                "role": .string("custom"),
                "content": (raw["content"] ?? .null) == .null ? .array([]) : raw["content"]!,
                "timestamp": timestamp,
            ]
            for key in ["customType", "display", "details"] {
                if let value = raw[key] { message[key] = value }
            }
            return [.object(message)]
        case T.branchSummary:
            guard let summary = raw["summary"]?.stringValue, !summary.isEmpty else { return [] }
            return [.object([
                "role": .string("branchSummary"), "summary": .string(summary),
                "fromId": raw["fromId"] ?? .null, "timestamp": timestamp,
            ])]
        case T.compaction:
            // Only a line that decodes as a compaction (with its system message) is one. The system message, then the
            // summary; an empty summary sends nothing (pi would send an empty summary message).
            guard case .compaction = entry.body else { return [] }
            var messages: [ConversationJSON] = []
            if let system = raw["systemMessage"], system != .null, system != .bool(false) { messages.append(system) }
            if let summary = raw["summary"]?.stringValue, !summary.isEmpty {
                messages.append(.object([
                    "role": .string("compactionSummary"), "summary": .string(summary),
                    "tokensBefore": raw["tokensBefore"] ?? .null, "timestamp": timestamp,
                ]))
            }
            return messages
        default:
            return []
        }
    }

    /// Ato 5186 point 3, by position: a toolResult answers a toolCall of the closest assistant message before it (the
    /// result comes after its call and before the next assistant). A call stays only when such a result is in the
    /// projection, and a result only when its call stays. Ids are matched within that window only, so providers that
    /// reuse ids such as `call_0` every turn are never paired across turns. Messages keep their slots; only content
    /// blocks or whole results go, except a hollow assistant: one that holds only tool calls (`isCallOnly`) none of
    /// which is answered in its window goes as a whole (nothing empty is shown or sent), and its calls are not counted
    /// as dropped. Its window still ends the window before it.
    /// - Returns: `hollowGroups`, the index in `groups` of every hollow assistant left out.
    static func pairToolCalls(_ groups: [[ConversationJSON]]) -> (messages: [[ConversationJSON]], droppedCalls: [String], droppedResults: [String], hollowGroups: [Int]) {
        // The window of every message: the position (group, index) of the closest assistant before it.
        var windows: [[Int?]] = []
        var answered: [Int: Set<String>] = [:]
        var position = 0
        var currentAssistant: Int?
        for messages in groups {
            var row: [Int?] = []
            for message in messages {
                switch message["role"]?.stringValue {
                case "assistant":
                    currentAssistant = position
                    row.append(position)
                case "toolResult":
                    row.append(currentAssistant)
                    if let window = currentAssistant, let id = message["toolCallId"]?.stringValue { answered[window, default: []].insert(id) }
                default:
                    row.append(currentAssistant)
                }
                position += 1
            }
            windows.append(row)
        }
        var keptCalls: [Int: Set<String>] = [:]
        var droppedCalls: [String] = []
        var hollowGroups: [Int] = []
        position = 0
        let withCalls: [[ConversationJSON?]] = groups.enumerated().map { groupIndex, messages in
            messages.map { message -> ConversationJSON? in
                defer { position += 1 }
                guard message["role"]?.stringValue == "assistant", case var .object(fields) = message,
                      let content = fields["content"]?.arrayValue
                else { return message }
                let answers = answered[position] ?? []
                if Self.isCallOnly(message), !content.contains(where: { answers.contains($0["id"]?.stringValue ?? "") }) {
                    hollowGroups.append(groupIndex)
                    return nil
                }
                var changed = false
                let kept = content.filter { block in
                    guard block["type"]?.stringValue == "toolCall" else { return true }
                    let id = block["id"]?.stringValue ?? ""
                    if answers.contains(id) {
                        keptCalls[position, default: []].insert(id)
                        return true
                    }
                    droppedCalls.append(id)
                    changed = true
                    return false
                }
                guard changed else { return message }
                fields["content"] = .array(kept)
                return .object(fields)
            }
        }
        var droppedResults: [String] = []
        let paired: [[ConversationJSON]] = zip(withCalls, windows).map { messages, rowWindows in
            zip(messages, rowWindows).compactMap { message, window in
                guard let message else { return nil }
                guard message["role"]?.stringValue == "toolResult" else { return message }
                let id = message["toolCallId"]?.stringValue ?? ""
                if let window, keptCalls[window]?.contains(id) == true { return message }
                droppedResults.append(id)
                return nil
            }
        }
        return (paired, droppedCalls, droppedResults, hollowGroups)
    }

    // MARK: Display

    /// What the conversation view shows for the active branch, in place: entries that are not erased (an erased
    /// assistant that keeps its tool calls shows just the calls), not side entries and not context edits. Messages show
    /// their latest context edit (mapping v2 section 6: our view shows the edited text; a `null` replacement hides the
    /// message, as it leaves pi's context). Assistant tool calls and tool results are paired the same way as the
    /// projection (no compaction cut for display), so a hollow assistant is not shown. Other entries (hints, legacy
    /// steps, select markers, …) come with `message == nil` and their data on `entry`.
    public struct DisplayItem: Sendable {
        public let entry: ConversationEntry
        public let message: PIAgentMessage?

        /// The `data` of a `flowdown.legacyStep` entry: a legacy tool or web search step that has no call.
        public var legacyStep: ConversationJSON? {
            guard case let .custom(customType, data) = entry.body, customType == ConversationFileFormat.CustomType.legacyStep else { return nil }
            return data
        }
    }

    public func displayItems(leafId: String? = nil) -> [DisplayItem] {
        let fullPath = path(to: leafId ?? activeLeafId)
        let edits = Self.latestEdits(fullPath)
        var path: [ConversationEntry] = []
        var raw: [[ConversationJSON]] = []
        for entry in fullPath where Self.isInContext(entry) && !Self.isSideEntry(entry) {
            if case .contextEdit = entry.body { continue }
            guard entry.message != nil, var message = line(id: entry.id)?.json["message"] else {
                path.append(entry)
                raw.append([])
                continue
            }
            if let edit = edits[entry.id] {
                guard let replacement = replacementContent(of: edit) else { continue }
                message = Self.applying(replacement, to: message)
            }
            path.append(entry)
            raw.append([message])
        }
        let paired = Self.pairToolCalls(raw).messages
        var items: [DisplayItem] = []
        for (entry, messages) in zip(path, paired) {
            if entry.message != nil {
                guard let message = messages.first else { continue }
                items.append(DisplayItem(entry: entry, message: try? ConversationJSONCoding.decode(PIAgentMessage.self, from: message)))
            } else {
                items.append(DisplayItem(entry: entry, message: nil))
            }
        }
        return items
    }
}
