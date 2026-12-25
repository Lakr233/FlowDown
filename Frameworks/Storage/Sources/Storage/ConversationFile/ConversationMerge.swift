import Foundation

/// Erasing an entry (mapping v2 section 6): the entry keeps its id, parentId, timestamp, type and role; its text,
/// reasoning and attachment blocks go; `fd.erased` is set, and `fd.attachments` keeps the names of the files it had
/// (`AttachmentCleanup`). The result depends only on the entry (and the kept tool calls when asked), so two devices that
/// erase the same entry write the same bytes.
///
/// pi does not know `fd.erased`, so an erased entry must also mean nothing to pi's projection:
/// - An erased `context_edit` points at itself (`targetId` = its own id, `replacement: null`). pi's
///   `projectContextEntry` then applies it to the edit entry, which has no context messages, so it changes nothing;
///   the target falls back to its previous edit, as in FlowDown (which skips erased edits).
/// - A `compaction` cannot be erased: an erase request leaves its line untouched (pi would still compact with an erased
///   one). Undoing a compaction means writing a later compaction or context edit.
/// - An erased assistant keeps `api`, `provider` and `model` (no content), so pi's model on that branch stays.
/// - An erased user message keeps `content: []`. pi would send it as an empty user message; continuing such a file in
///   pi can fail with providers that reject empty content (accepted, see the mapping notes).
public enum ConversationErasure {
    /// In an erased entry's `fd`. An older version leaves it alone, or drops it with the entry's other fields: then the files
    /// stay.
    static let attachmentsKey = "attachments"

    /// Stored in the form a parsed line has (integral numbers as `.int`), so a value read back from a file compares equal.
    public static let zeroUsage: ConversationJSON = {
        let encoded = (try? ConversationJSONCoding.encode(PIUsage.zero)) ?? .object([:])
        return (try? ConversationJSON.parse(encoded.canonicalData())) ?? encoded
    }()

    /// - Parameters:
    ///   - rev: the new `fd.rev` (the deletion time, ms). Nil keeps the entry's own.
    ///   - erasedBy: set only by the merge closure for an entry whose `fd.versionOf` target was erased.
    ///   - keepToolCalls: deleting an assistant that called tools keeps its toolCall blocks (and so its results).
    ///   - listsAttachments: false only to compare entries (`ConversationMerge.comparisonBytes`).
    public static func erasedJSON(
        _ json: ConversationJSON, rev: Int64? = nil, erasedBy: String? = nil, keepToolCalls: Bool = false, listsAttachments: Bool = true,
    ) -> ConversationJSON {
        guard case let .object(fields) = json, fields["type"]?.stringValue != ConversationFileFormat.EntryType.compaction else { return json }
        var result: [String: ConversationJSON] = [:]
        for key in ["type", "id", "parentId", "timestamp"] { result[key] = fields[key] ?? (key == "parentId" ? .null : nil) }
        var fd: [String: ConversationJSON] = [:]
        if let pts = fields["fd"]?["pts"] { fd["pts"] = pts }
        if let rev { fd["rev"] = .int(rev) } else if let old = fields["fd"]?["rev"] { fd["rev"] = old }
        fd["erased"] = .bool(true)
        if let erasedBy { fd["erasedBy"] = .string(erasedBy) }
        let attachments = listsAttachments ? AttachmentCleanup.names(in: json) : []
        if !attachments.isEmpty { fd[attachmentsKey] = .array(attachments.sorted().map(ConversationJSON.string)) }
        result["fd"] = .object(fd)

        typealias T = ConversationFileFormat.EntryType
        switch fields["type"]?.stringValue {
        case T.message:
            if let message = fields["message"] { result["message"] = erasedMessage(message, keepToolCalls: keepToolCalls) }
        case T.custom:
            if let customType = fields["customType"] { result["customType"] = customType }
        case T.customMessage:
            if let customType = fields["customType"] { result["customType"] = customType }
            result["content"] = .string("")
            result["display"] = .bool(false)
        case T.contextEdit:
            // Pointed at itself: pi applies it to nothing (a `null` replacement on the old target would drop the target).
            result["targetId"] = fields["id"] ?? .null
            result["replacement"] = .null
        case T.label:
            if let targetId = fields["targetId"] { result["targetId"] = targetId }
        case T.branchSummary:
            if let fromId = fields["fromId"] { result["fromId"] = fromId }
            result["summary"] = .string("")
        case T.modelChange:
            result["provider"] = fields["provider"] ?? .string("")
            result["modelId"] = fields["modelId"] ?? .string("")
        case T.thinkingLevelChange:
            result["thinkingLevel"] = fields["thinkingLevel"] ?? .string("off")
        default:
            break
        }
        return .object(result)
    }

    static func erasedMessage(_ message: ConversationJSON, keepToolCalls: Bool) -> ConversationJSON {
        guard case let .object(fields) = message else { return message }
        let role = fields["role"]?.stringValue ?? ""
        var result: [String: ConversationJSON] = ["role": .string(role)]
        if let timestamp = fields["timestamp"] { result["timestamp"] = timestamp }
        var keptFD: [String: ConversationJSON] = [:]
        if let versionOf = fields["fd"]?["versionOf"] { keptFD["versionOf"] = versionOf }
        switch role {
        case "system":
            result["content"] = .string("")
        case "user":
            result["content"] = .array([])
        case "assistant":
            let calls = keepToolCalls ? (fields["content"]?.arrayValue ?? []).filter { $0["type"]?.stringValue == "toolCall" } : []
            if !calls.isEmpty, let group = fields["fd"]?["toolCallGroup"] { keptFD["toolCallGroup"] = group }
            result["content"] = .array(calls)
            // Kept so pi's model setting on this branch does not reset (pi reads the last assistant on the path).
            for key in ["api", "provider", "model"] { result[key] = fields[key]?.stringValue.map(ConversationJSON.string) ?? .string("") }
            result["usage"] = zeroUsage
            result["stopReason"] = .string(calls.isEmpty ? "stop" : "toolUse")
        case "toolResult":
            result["toolCallId"] = .string("")
            result["toolName"] = .string("")
            result["content"] = .array([])
            result["isError"] = .bool(false)
        case "custom":
            if let customType = fields["customType"] { result["customType"] = customType }
            result["content"] = .string("")
            result["display"] = .bool(false)
        default:
            break
        }
        if !keptFD.isEmpty { result["fd"] = .object(keptFD) }
        return .object(result)
    }

    /// A compaction line comes back unchanged, bytes included (it cannot be erased).
    public static func erasedLine(
        _ line: ConversationLine, rev: Int64? = nil, erasedBy: String? = nil, keepToolCalls: Bool = false, listsAttachments: Bool = true,
    ) -> ConversationLine {
        guard line.type != ConversationFileFormat.EntryType.compaction else { return line }
        return ConversationLine(json: erasedJSON(line.json, rev: rev, erasedBy: erasedBy, keepToolCalls: keepToolCalls, listsAttachments: listsAttachments))
    }

    /// Rewrites a file with the given entries erased (deletion is rare, so the whole file is rewritten). Other lines
    /// keep their bytes. An assistant that called tools keeps its toolCall blocks unless `dropToolCalls` holds its id.
    /// `calls`: per assistant, the calls it loses while the rest of it stays (`line(_:without:rev:)`).
    /// Compaction ids are ignored (a compaction cannot be erased).
    public static func erase(ids: Set<String>, rev: Int64, in file: Data, dropToolCalls: Set<String> = [], calls: [String: Set<String>] = [:]) -> Data {
        var contents = ConversationFileContents.parse(file)
        contents.lines = contents.lines.map { erased($0, ids: ids, rev: rev, dropToolCalls: dropToolCalls, calls: calls) }
        return contents.serialized()
    }

    /// What `erase(ids:rev:in:dropToolCalls:calls:)` makes of one line.
    static func erased(_ line: ConversationLine, ids: Set<String>, rev: Int64, dropToolCalls: Set<String>, calls: [String: Set<String>]) -> ConversationLine {
        guard let id = line.id else { return line }
        // An edit of a reply holds the reply's calls again.
        let reply = line.type == ConversationFileFormat.EntryType.contextEdit ? line.json["targetId"]?.stringValue : id
        let kept = reply.flatMap { calls[$0] }.map { Self.line(line, without: $0, rev: rev) } ?? line
        return ids.contains(id) ? erasedLine(kept, rev: rev, keepToolCalls: !dropToolCalls.contains(id)) : kept
    }

    /// An assistant's line, or an edit's, without the given calls, whose results are erased: everything else it says and
    /// calls stays. Its `fd.rev` is newer than it was, so it wins over the whole line another device still has. A line with
    /// none of them comes back unchanged, bytes included.
    static func line(_ line: ConversationLine, without calls: Set<String>, rev: Int64) -> ConversationLine {
        let holder = line.type == ConversationFileFormat.EntryType.contextEdit ? "replacement" : "message"
        guard case var .object(fields) = line.json, case var .object(message)? = fields[holder], let content = message["content"]?.arrayValue else { return line }
        func isCall(_ block: ConversationJSON) -> Bool { block["type"]?.stringValue == "toolCall" }
        let kept = content.filter { !isCall($0) || !calls.contains($0["id"]?.stringValue ?? "") }
        guard kept.count < content.count else { return line }
        message["content"] = .array(kept)
        if !kept.contains(where: isCall) {
            if message["stopReason"]?.stringValue == "toolUse" { message["stopReason"] = .string("stop") }
            if var fd = message["fd"]?.objectValue {
                fd["toolCallGroup"] = nil
                message["fd"] = fd.isEmpty ? nil : .object(fd)
            }
        }
        fields[holder] = .object(message)
        var fd = line.entryFD
        fd["rev"] = .int(max(rev, line.rev.map(ConversationTimestamp.after) ?? .min))
        fields["fd"] = .object(fd)
        return ConversationLine(json: .object(fields))
    }
}

/// Deterministic merge of conversation files (mapping v2 section 7).
///
/// 1. Headers must share the session id; the smaller header bytes win. An input whose first line is missing or
///    unreadable (parsing drops the bad line) takes the header of the others; only when no input has one is it an error.
/// 2. Entries are united by id. For one id the winner is chosen by, in order: directly erased wins; larger `fd.rev`;
///    larger `fd.pts` (written into migrated entries: the time of the parent; under a stand-in tool-call group, the
///    stand-in's own pts; left out under an assistant the converter had to guess. So the version of a device that has
///    the real parent wins, then the stand-in's place, then the guess); between two directly erased versions, the one
///    that kept more toolCall blocks (`keptCallCount`); larger bytes.
///    The two records the conversion of 5.x data makes of the conversation's title and of its icon, favourite and auto-rename
///    are the exception: the winner's fields that are the same in the other one keep the time that one has for them
///    (`ConversationInfo.line(_:unchangedSince:)`), so what 6.0 changed in between stays. A value that 5.x changed and changed
///    back counts as not changed. With three or more versions of such a record the time can depend on the order they are merged
///    in; it only ever gets earlier, so devices agree once their results are merged again.
/// 3. Closure (Ato 5186): an entry whose `message.fd.versionOf` target is erased is erased too (`fd.erasedBy`).
/// 4. Order: parents before children; among entries ready to be written, smaller (timestamp, id) first; entries whose
///    parent is missing are roots.
///
/// But for the times of those two records, the closure has to keep the merge associative with three or more inputs. A closure-erased entry therefore does not
/// win by being erased: it ranks exactly like the entry it was made from, just above it. For entries that carry
/// `fd.versionOf`, step 2's byte comparison compares the erased forms first (then the full bytes), so the order of
/// two candidates is the order of their erased forms and erasing never reorders them. Entries without `fd.versionOf`
/// compare by plain bytes, as the spec says.
public enum ConversationMerge {
    public enum MergeError: Error, Equatable, CustomStringConvertible {
        case headerMismatch([String])
        case missingHeader

        public var description: String {
            switch self {
            case let .headerMismatch(ids): "conversation files belong to different sessions: \(ids.joined(separator: ", "))"
            case .missingHeader: "no conversation file has a session header"
            }
        }
    }

    public struct Result: Sendable {
        public var data: Data
        public var contents: ConversationFileContents
        /// Lines dropped while reading the inputs (malformed, or entries without an id).
        public var droppedLineCount: Int
    }

    public static func merge(_ files: [Data]) throws -> Result {
        try merge(contents: files.map(ConversationFileContents.parse))
    }

    public static func merge(contents inputs: [ConversationFileContents]) throws -> Result {
        let dropped = inputs.reduce(0) { $0 + $1.skippedLineNumbers.count }
        if dropped > 0 { Logger.database.infoFile("[ConversationMerge] dropped \(dropped) unreadable line(s)") }
        let headers = inputs.compactMap(\.header)
        if headers.isEmpty, inputs.contains(where: { !$0.lines.isEmpty }) { throw MergeError.missingHeader }
        let sessionIds = Set(headers.compactMap(\.id))
        if sessionIds.count > 1 { throw MergeError.headerMismatch(sessionIds.sorted()) }
        let header = headers.min { lessBytes($0.raw, $1.raw) }

        let convertedIds = Set(sessionIds.flatMap(ConversationInfo.convertedIds))
        var winners: [String: ConversationLine] = [:]
        for input in inputs {
            for line in input.lines {
                guard let id = line.id else { continue }
                if let current = winners[id] {
                    let isNewer = ranks(line, above: current)
                    let (winner, other) = isNewer ? (line, current) : (current, line)
                    if convertedIds.contains(id) {
                        winners[id] = ConversationInfo.line(winner, unchangedSince: other)
                    } else if isNewer {
                        winners[id] = winner
                    }
                } else {
                    winners[id] = line
                }
            }
        }
        applyVersionClosure(&winners)
        let contents = ConversationFileContents(header: header, lines: ordered(Array(winners.values)))
        return Result(data: contents.serialized(), contents: contents, droppedLineCount: dropped)
    }

    /// Puts a single file into merge form (the same bytes `merge` would produce for it alone).
    public static func normalize(_ file: Data) throws -> Data { try merge([file]).data }

    // MARK: Winner

    static func lessBytes(_ lhs: Data, _ rhs: Data) -> Bool { lhs.lexicographicallyPrecedes(rhs) }

    /// Strict total order on candidates for one id; `true` when `line` beats `other`.
    public static func ranks(_ line: ConversationLine, above other: ConversationLine) -> Bool {
        if line.raw == other.raw { return false }
        if line.isErasedDirectly != other.isErasedDirectly { return line.isErasedDirectly }
        let lhsRev = line.rev ?? .min, rhsRev = other.rev ?? .min
        if lhsRev != rhsRev { return lhsRev > rhsRev }
        let lhsPts = line.pts ?? .min, rhsPts = other.pts ?? .min
        if lhsPts != rhsPts { return lhsPts > rhsPts }
        let lhsCalls = keptCallCount(line), rhsCalls = keptCallCount(other)
        if lhsCalls != rhsCalls { return lhsCalls > rhsCalls }
        let lhsKey = comparisonBytes(line), rhsKey = comparisonBytes(other)
        if lhsKey != rhsKey { return lessBytes(rhsKey, lhsKey) }
        let lhsStub = line.erasedBy != nil, rhsStub = other.erasedBy != nil
        if lhsStub != rhsStub { return lhsStub }
        return lessBytes(other.raw, line.raw)
    }

    /// The toolCall blocks a directly erased assistant kept (0 for any other line). Devices can erase the same reply at
    /// the same time and differ only in what they could keep: the calls each rebuilt from the tool rows it has (all of
    /// them, some, or none) and the model, from metadata one of them had already cleared. Neither copy is shown, but the
    /// results hang under the reply and pair with its calls, so the copy with more calls wins whatever its bytes (by
    /// bytes `[c1]` beats `[c1, c2]`: `]` sorts above `,`). Only directly erased lines count: a closure-erased line keeps
    /// no calls and ranks like its live original, which never counts either, so the closure still never reorders.
    static func keptCallCount(_ line: ConversationLine) -> Int {
        guard line.isErasedDirectly, line.json["message"]?["role"]?.stringValue == "assistant",
              let content = line.json["message"]?["content"]?.arrayValue else { return 0 }
        return content.reduce(0) { $0 + ($1["type"]?.stringValue == "toolCall" ? 1 : 0) }
    }

    /// Without the files' names, as the versions before those were kept compare: all devices must choose the same one.
    static func comparisonBytes(_ line: ConversationLine) -> Data {
        guard let target = line.versionOf else { return line.raw }
        return closureErased(line, target: target, listsAttachments: false).raw
    }

    static func closureErased(_ line: ConversationLine, target: String, listsAttachments: Bool = true) -> ConversationLine {
        // Closure-erased form: kept fields plus the original's rev and pts, so it ranks like the original.
        ConversationErasure.erasedLine(line, rev: nil, erasedBy: target, keepToolCalls: false, listsAttachments: listsAttachments)
    }

    /// Erases, to a fixed point, every entry whose `fd.versionOf` target is erased.
    static func applyVersionClosure(_ winners: inout [String: ConversationLine]) {
        var erased = Set(winners.compactMap { $0.value.isErased ? $0.key : nil })
        var changed = true
        while changed {
            changed = false
            for (id, line) in winners where !line.isErased {
                guard let target = line.versionOf, erased.contains(target) else { continue }
                winners[id] = closureErased(line, target: target)
                erased.insert(id)
                changed = true
            }
        }
    }

    // MARK: Order

    struct SortKey: Comparable {
        let time: Int64
        let id: [UInt8]
        static func < (lhs: SortKey, rhs: SortKey) -> Bool {
            lhs.time != rhs.time ? lhs.time < rhs.time : lhs.id.lexicographicallyPrecedes(rhs.id)
        }
    }

    /// Topological order: a parent before its children; among ready entries the smallest (timestamp, id) first. Entries
    /// whose parent is missing start as roots. Cycles (only in damaged files) are broken at their smallest entry.
    public static func ordered(_ lines: [ConversationLine]) -> [ConversationLine] {
        var byId: [String: ConversationLine] = [:]
        for line in lines { if let id = line.id { byId[id] = line } }
        var keys: [String: SortKey] = [:]
        var children: [String: [String]] = [:]
        var pending: [String: Int] = [:]
        var heap = MinHeap<SortKey, String>()
        for (id, line) in byId {
            keys[id] = SortKey(time: line.timestampMilliseconds ?? .min, id: Array(id.utf8))
            if let parent = line.parentId, parent != id, byId[parent] != nil {
                children[parent, default: []].append(id)
                pending[id] = 1
            }
        }
        for (id, key) in keys where pending[id] == nil { heap.push(key, id) }
        var result: [ConversationLine] = []
        result.reserveCapacity(byId.count)
        var written: Set<String> = []
        while result.count < byId.count {
            if heap.isEmpty {
                // Every remaining entry waits on another: a cycle. Start from the smallest one.
                let next = keys.filter { !written.contains($0.key) }.min { $0.value < $1.value }!
                pending[next.key] = nil
                heap.push(next.value, next.key)
            }
            guard let (_, id) = heap.pop() else { break }
            guard !written.contains(id) else { continue }
            written.insert(id)
            result.append(byId[id]!)
            for child in children[id] ?? [] where !written.contains(child) && pending[child] != nil {
                pending[child] = nil
                heap.push(keys[child]!, child)
            }
        }
        return result
    }
}

struct MinHeap<Key: Comparable, Value> {
    private var storage: [(Key, Value)] = []
    var isEmpty: Bool { storage.isEmpty }

    mutating func push(_ key: Key, _ value: Value) {
        storage.append((key, value))
        var child = storage.count - 1
        while child > 0 {
            let parent = (child - 1) / 2
            guard storage[child].0 < storage[parent].0 else { break }
            storage.swapAt(child, parent)
            child = parent
        }
    }

    mutating func pop() -> (Key, Value)? {
        guard !storage.isEmpty else { return nil }
        storage.swapAt(0, storage.count - 1)
        let top = storage.removeLast()
        var parent = 0
        while true {
            let left = parent * 2 + 1, right = left + 1
            var smallest = parent
            if left < storage.count, storage[left].0 < storage[smallest].0 { smallest = left }
            if right < storage.count, storage[right].0 < storage[smallest].0 { smallest = right }
            guard smallest != parent else { break }
            storage.swapAt(parent, smallest)
            parent = smallest
        }
        return top
    }
}
