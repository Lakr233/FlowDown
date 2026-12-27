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
    /// The active leaf, worked out once when the tree is built. From the roots down, at every fork the branch whose
    /// latest live entry comes last in the canonical line order (`ConversationMerge.ordered`: a parent before its
    /// children, then by (timestamp, id)), among the branches that lead somewhere (`branchPoints`); where none below an
    /// entry does, the latest live entry below it. Live: not erased, not a side entry, and not a call-only assistant
    /// (`isCallOnly`: at the end of its branch nothing answers it, so the view leaves it out as hollow; a result that
    /// answers it is live itself), nor a compaction whose closest ancestor that is not a compaction is erased
    /// (`isStranded`). When every branch leads somewhere, as in a file without hollow replies or context
    /// edits, this is simply the latest live entry. With no live entry at all, the last entry that is not a side entry
    /// (deterministic; nothing on that branch is shown or sent), skipping a compaction left in an erased subtree
    /// (`isStranded`) and what hangs below it.
    ///
    /// Timestamps grow down a branch, so the latest entry is the latest (timestamp, id), except that an entry written in
    /// the same millisecond as its parent comes after it whatever the ids: a reply never loses to the hint it hangs on.
    ///
    /// pi opens a file at its last line. That line is on this branch only when the file is in canonical order (as the
    /// converter and merging write it) and the newest entries are neither erased nor hollow on another branch. Cases
    /// where it is not: a file appended to without sorting again, whose last line can be older than an entry above it;
    /// a file whose latest retry was deleted (its erased line, or a title under it, is the last line: pi stops there,
    /// FlowDown at the reply before it); and a file whose newest entry is a hollow reply beside the real one. A writer
    /// that leaves the last line off this branch appends a `flowdown.select` under this leaf, so pi opens the file on the
    /// same branch (mapping v4).
    public private(set) var activeLeafId: String?
    private let indexById: [String: Int]
    private let childIndexes: [String: [Int]]
    /// Per entry (by position): the leaf its branch opens at (see `activeLeafId`, from that entry down), or -1.
    private var branchLeaf: [Int] = []
    /// Per entry (by position): whether its branch leads somewhere (see `branches(at:)`).
    private var leadsSomewhere: [Bool] = []
    /// Per entry (by position): its place in the canonical line order (`ConversationMerge.ordered`), or -1.
    private var canonicalRank: [Int] = []
    /// The migrated previous versions of each reply (`versions(of:)`), by position, oldest first: worked out once, as the
    /// rows ask for every reply's.
    private let versionIndexes: [String: [Int]]

    /// How `indexBranches` finds what the view at a leaf shows. `.sharedWalk` (the default) works it out for every leaf
    /// in one walk from the roots; `.viewPerLeaf` builds the whole view once per leaf, as step 1 did (quadratic with many
    /// leaves below a context edit). Both give the same result; tests compare them.
    enum BranchIndexing { case sharedWalk, viewPerLeaf }

    public init(contents: ConversationFileContents) { self.init(contents: contents, indexing: .sharedWalk) }

    init(contents: ConversationFileContents, indexing: BranchIndexing) {
        var lines: [ConversationLine] = []
        var entries: [ConversationEntry] = []
        for line in contents.lines {
            guard let entry = try? line.entry() else { continue }
            lines.append(line)
            entries.append(entry)
        }
        self.init(header: contents.header, lines: lines, entries: entries, indexing: indexing)
    }

    /// Lines already decoded: `entries[i]` is `lines[i].entry()`, and lines whose entry does not decode are left out.
    init(header: ConversationLine?, lines: [ConversationLine], entries: [ConversationEntry], indexing: BranchIndexing = .sharedWalk) {
        self.header = header
        self.lines = lines
        self.entries = entries
        var index: [String: Int] = [:]
        // pi's buildEntryIndex: a later line with the same id replaces an earlier one.
        for (position, entry) in entries.enumerated() { index[entry.id] = position }
        indexById = index
        var children: [String: [Int]] = [:]
        for (position, entry) in entries.enumerated() where index[entry.id] == position {
            if let parent = entry.parentId, parent != entry.id { children[parent, default: []].append(position) }
        }
        childIndexes = children
        var versions: [String: [Int]] = [:]
        for (position, entry) in entries.enumerated() where !entry.isErased {
            if let replyId = entry.message?.fd?.versionOf { versions[replyId, default: []].append(position) }
        }
        versionIndexes = versions.mapValues { positions in positions.sorted { Self.timeKey(entries[$0]) < Self.timeKey(entries[$1]) } }
        let branches = indexBranches(indexing)
        branchLeaf = branches.leaf
        leadsSomewhere = branches.leads
        canonicalRank = branches.rank
        activeLeafId = branches.activeLeaf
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
    /// message is hollow on a branch where none of its calls is answered in its window (see `pairToolCalls`): it is then
    /// neither shown nor sent. That is the one rule for hollow replies: the view (`displayItems`) and the request
    /// (`projection`) apply it on their branch, after context edits; forks and the leaf go by the view (`branchPoints`,
    /// `activeLeafId`). Records that end up like that after merging: the stand-in `<group>.call` of a device that never
    /// got the reply, once the results hang under the real reply; and an erased reply that a device took for a group's
    /// owner by position, when the results hang elsewhere.
    static func isCallOnly(_ message: ConversationJSON) -> Bool {
        guard message["role"]?.stringValue == "assistant", let content = message["content"]?.arrayValue, !content.isEmpty else { return false }
        return content.allSatisfy { $0["type"]?.stringValue == "toolCall" }
    }

    static func timeKey(_ entry: ConversationEntry) -> ConversationMerge.SortKey {
        ConversationMerge.SortKey(time: ConversationTimestamp.milliseconds(of: entry.timestamp) ?? .min, id: Array(entry.id.utf8))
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

    /// The entries from `entryId` down to `leafId` (both included, `entryId` first): the end of `path(to: leafId)` from
    /// `entryId` on, without walking up to the root. Nil when `entryId` is not above `leafId`.
    func segment(from entryId: String, to leafId: String) -> [ConversationEntry]? {
        guard var current = entry(id: leafId) else { return nil }
        var segment = [current]
        var seen: Set<String> = [current.id]
        while current.id != entryId {
            guard let parent = current.parentId, let next = entry(id: parent), seen.insert(next.id).inserted else { return nil }
            segment.append(next)
            current = next
        }
        return segment.reversed()
    }

    /// Entries on the path with two or more branches (`branches(at:)`).
    public func branchPoints(on path: [ConversationEntry]) -> [String] {
        path.filter { entry in
            (childIndexes[entry.id] ?? []).filter { leadsSomewhere[$0] }.count >= 2
        }.map(\.id)
    }

    /// A branch a switch can open: a child of the entry it hangs on, and the leaf to select for it.
    public struct Branch: Sendable, Equatable {
        /// The child the branch starts with.
        public let entryId: String
        /// The leaf the branch opens at (`leafId(below: entryId)`).
        public let leafId: String
    }

    /// The branches at an entry, what a switch there offers: its children that lead somewhere, oldest first (canonical
    /// line order). A child leads somewhere when the view at the leaf its branch opens at shows that child or an entry
    /// below it. A branch that is erased, a side entry, a hollow reply, or a reply a context edit left hollow shows
    /// nothing of its own: it is left out, even where `leafId(below:)` names a leaf under it (a context edit below a
    /// reply it emptied). An entry with two or more branches is a branch point (`branchPoints`).
    public func branches(at entryId: String) -> [Branch] {
        (childIndexes[entryId] ?? [])
            .filter { leadsSomewhere[$0] }
            .sorted { canonicalRank[$0] < canonicalRank[$1] }
            .map { Branch(entryId: entries[$0].id, leafId: entries[branchLeaf[$0]].id) }
    }

    /// The leaf the branch from `entryId` opens at: as `activeLeafId`, from that entry down. Nil when nothing below it
    /// (the entry included) is live. A leaf here does not make the entry a branch (see `branches(at:)`).
    public func leafId(below entryId: String) -> String? {
        guard let position = indexById[entryId], branchLeaf[position] >= 0 else { return nil }
        return entries[branchLeaf[position]].id
    }

    /// The branches that start at a root (an entry with no parent, such as a message written beside the first one): as
    /// `branches(at:)` for the roots. Two or more make the conversation's first entry a branch point of its own.
    public func rootBranches() -> [Branch] {
        entries.indices
            .filter { indexById[entries[$0].id] == $0 && leadsSomewhere[$0] && (entries[$0].parentId.flatMap { indexById[$0] } == nil || entries[$0].parentId == entries[$0].id) }
            .sorted { canonicalRank[$0] < canonicalRank[$1] }
            .map { Branch(entryId: entries[$0].id, leafId: entries[branchLeaf[$0]].id) }
    }

    /// The message an entry shows on the branch that ends at `leafId` (the active branch when nil): its raw JSON with the
    /// latest context edit on that branch applied. Nil when it is not a message, or an edit hides it.
    public func shownMessage(of entryId: String, leafId: String? = nil) -> ConversationJSON? {
        shownMessage(of: entryId, edits: Self.latestEdits(path(to: leafId ?? activeLeafId)))
    }

    /// The same with the branch's latest edits (`latestEdits` of its path) worked out once by the caller, for a caller
    /// that asks about many entries of one branch.
    func shownMessage(of entryId: String, edits: [String: ConversationEntry]) -> ConversationJSON? {
        guard let message = line(id: entryId)?.json["message"] else { return nil }
        guard let edit = edits[entryId] else { return message }
        return replacementContent(of: edit).map { Self.applying($0, to: message) }
    }

    /// Live (see `activeLeafId`): not erased, not a side entry, not a call-only assistant, and not a compaction left in
    /// an erased subtree (`isStranded`).
    func isLive(_ position: Int) -> Bool {
        let entry = entries[position]
        guard !entry.isErased, !Self.isSideEntry(entry) else { return false }
        if case .compaction = entry.body { return !isStranded(position) }
        return !(lines[position].json["message"].map(Self.isCallOnly) ?? false)
    }

    /// A compaction whose closest ancestor that is not a compaction is erased: what it summarizes was deleted with it
    /// ("delete this and after" erases a whole subtree, and `ConversationErasure` never erases a compaction line, so pi
    /// reads the file as before). It is not live, so it never makes a branch or a leaf on its own; it still applies to a
    /// live entry below it, as before.
    func isStranded(_ position: Int) -> Bool {
        var seen: Set<Int> = [position]
        var current = position
        while let parent = entries[current].parentId, let index = indexById[parent], seen.insert(index).inserted {
            if case .compaction = entries[index].body {
                current = index
                continue
            }
            return entries[index].isErased
        }
        return false
    }

    /// Works out, bottom-up in canonical order, the leaf every branch opens at and whether it leads somewhere, then the
    /// active leaf from the roots. Context edits and results that answer nothing are rare: what the view shows is worked
    /// out only for a leaf with a context edit on its path, or a tool result; any other live entry is shown at the end
    /// of its own branch. For those leaves, one walk from the roots finds, per leaf, the deepest entry its view shows
    /// (`deepestShownDepths`), instead of building the whole view once per leaf (`.viewPerLeaf`, step 1: many leaves
    /// below a context edit made that quadratic).
    func indexBranches(_ indexing: BranchIndexing = .sharedWalk) -> (leaf: [Int], leads: [Bool], rank: [Int], activeLeaf: String?) {
        let count = entries.count
        var rank = [Int](repeating: -1, count: count)
        var byRank: [Int] = []
        for line in ConversationMerge.ordered(lines) {
            guard let id = line.id, let position = indexById[id], rank[position] < 0 else { continue }
            rank[position] = byRank.count
            byRank.append(position)
        }
        func parentPosition(_ position: Int) -> Int? {
            guard let parent = entries[position].parentId, let index = indexById[parent], index != position else { return nil }
            return index
        }
        // Whether a context edit that is not erased is on the path to the entry (the entry included).
        var editOnPath = [Bool](repeating: false, count: count)
        for position in byRank {
            var edit = false
            if !entries[position].isErased, case .contextEdit = entries[position].body { edit = true }
            if let parent = parentPosition(position), editOnPath[parent] { edit = true }
            editOnPath[position] = edit
        }
        // Per entry: its depth on its path and, as a leaf, the depth of the deepest entry its view shows (worked out on
        // first need, in one walk, for every entry a branch can open at: the latest live entry below some entry).
        var walked: (depth: [Int], deepest: [Int])?
        func walk() -> (depth: [Int], deepest: [Int]) {
            var latestLive = [Int](repeating: -1, count: count)
            var leaves = [Bool](repeating: false, count: count)
            for position in byRank.reversed() {
                var latestHere = isLive(position) ? rank[position] : -1
                for child in childIndexes[entries[position].id] ?? [] { latestHere = max(latestHere, latestLive[child]) }
                latestLive[position] = latestHere
                if latestHere >= 0 { leaves[byRank[latestHere]] = true }
            }
            return deepestShownDepths(byRank: byRank, isRoot: { parentPosition($0) == nil }, leaves: leaves)
        }
        // `.viewPerLeaf`, and leaves the walk does not reach (a parent cycle, damaged files only): per leaf, the deepest
        // index on its path of an entry the view shows there (-1: none), and the path's indexes.
        var views: [Int: (deepest: Int, indexes: [String: Int])] = [:]
        var shownAtEnd: [Int: Bool] = [:]
        func shows(leaf: Int, below position: Int) -> Bool {
            if !editOnPath[leaf] {
                let shown = shownAtEnd[leaf] ?? showsItself(entries[leaf])
                shownAtEnd[leaf] = shown
                // The leaf is the entry or below it.
                if shown { return true }
            }
            if indexing == .sharedWalk {
                if walked == nil { walked = walk() }
                if let walked, walked.depth[leaf] >= 0, walked.deepest[leaf] >= -1 {
                    // The entry is on the leaf's path (the leaf is the entry or below it).
                    return walked.depth[position] <= walked.deepest[leaf]
                }
            }
            if views[leaf] == nil {
                let branch = self.path(to: entries[leaf].id)
                let shown = Set(shownEntries(on: branch).map(\.entry.id))
                var indexes: [String: Int] = [:]
                var deepest = -1
                for (index, entry) in branch.enumerated() {
                    indexes[entry.id] = index
                    if shown.contains(entry.id) { deepest = index }
                }
                views[leaf] = (deepest, indexes)
            }
            guard let view = views[leaf], let index = view.indexes[entries[position].id] else { return false }
            return index <= view.deepest
        }
        var latest = [Int](repeating: -1, count: count)
        var leaf = [Int](repeating: -1, count: count)
        var leads = [Bool](repeating: false, count: count)
        for position in byRank.reversed() {
            var latestHere = isLive(position) ? rank[position] : -1
            var pick = -1
            for child in childIndexes[entries[position].id] ?? [] {
                latestHere = max(latestHere, latest[child])
                if leads[child], pick < 0 || latest[child] > latest[pick] { pick = child }
            }
            latest[position] = latestHere
            leaf[position] = pick >= 0 ? leaf[pick] : (latestHere >= 0 ? byRank[latestHere] : -1)
            leads[position] = leaf[position] >= 0 && shows(leaf: leaf[position], below: position)
        }
        var pick = -1
        for position in byRank where parentPosition(position) == nil {
            if leads[position], pick < 0 || latest[position] > latest[pick] { pick = position }
        }
        if pick >= 0 { return (leaf, leads, rank, entries[leaf[pick]].id) }
        // No root leads somewhere: the latest live entry.
        if let latestLive = latest.max(), latestLive >= 0 { return (leaf, leads, rank, entries[byRank[latestLive]].id) }
        // Nothing live: the last entry that is not a side entry, nor a compaction or below one stranded in an erased
        // subtree (what is written next would hang there and send its summary).
        let fallback = byRank.last { position in
            guard !Self.isSideEntry(entries[position]) else { return false }
            var seen: Set<Int> = []
            var current: Int? = position
            while let index = current, seen.insert(index).inserted {
                if case .compaction = entries[index].body, isStranded(index) { return false }
                current = parentPosition(index)
            }
            return true
        }
        return (leaf, leads, rank, fallback.map { entries[$0].id })
    }

    /// Whether the view at the end of a live entry's own branch shows it, for a branch without a context edit (decided
    /// without building the view): every live entry is shown there except a tool result that answers no call of the
    /// closest assistant above it in the view (its window, see `pairToolCalls`).
    func showsItself(_ entry: ConversationEntry) -> Bool {
        guard entry.message != nil else { return true }
        guard let message = line(id: entry.id)?.json["message"] else { return false }
        guard message["role"]?.stringValue == "toolResult" else { return true }
        guard let callId = message["toolCallId"]?.stringValue else { return false }
        var seen: Set<String> = [entry.id]
        var current = entry.parentId.flatMap { self.entry(id: $0) }
        while let node = current, seen.insert(node.id).inserted {
            if node.message != nil, Self.isInContext(node), !Self.isSideEntry(node), let raw = line(id: node.id)?.json["message"],
               raw["role"]?.stringValue == "assistant"
            {
                return (raw["content"]?.arrayValue ?? []).contains { $0["type"]?.stringValue == "toolCall" && ($0["id"]?.stringValue ?? "") == callId }
            }
            current = node.parentId.flatMap { self.entry(id: $0) }
        }
        return false
    }

    /// One walk from the roots, keeping the path and, per target, the context edits on it (`latestEdits` of the path to
    /// the entry the walk is at is the last edit of each list). Per entry it reaches: its depth on its path; and for each
    /// of `leaves`, the depth on its path of the deepest entry `shownEntries(on: path(to: leaf))` shows, or -1 (-2 for
    /// the others: not worked out). An entry in a parent cycle (damaged files only) is not reached: depth -1.
    func deepestShownDepths(byRank: [Int], isRoot: (Int) -> Bool, leaves: [Bool]) -> (depth: [Int], deepest: [Int]) {
        var depth = [Int](repeating: -1, count: entries.count)
        var deepest = [Int](repeating: -2, count: entries.count)
        var path: [Int] = []
        var edits: [String: [Int]] = [:]
        func editTarget(_ position: Int) -> String? {
            guard !entries[position].isErased, case let .contextEdit(targetId, _) = entries[position].body else { return nil }
            return targetId
        }
        var work: [(position: Int, entering: Bool)] = byRank.filter(isRoot).reversed().map { ($0, true) }
        while let step = work.popLast() {
            let position = step.position
            guard step.entering else {
                path.removeLast()
                if let target = editTarget(position) { edits[target]?.removeLast() }
                continue
            }
            guard depth[position] < 0 else { continue }
            depth[position] = path.count
            path.append(position)
            if let target = editTarget(position) { edits[target, default: []].append(position) }
            if leaves[position] { deepest[position] = deepestShown(on: path, edits: edits) }
            work.append((position, false))
            for child in (childIndexes[entries[position].id] ?? []).reversed() { work.append((child, true)) }
        }
        return (depth, deepest)
    }

    /// `shownEntries(on:)` read from the end of the path up, as far as the deepest entry it shows: the depth of that
    /// entry, or -1. Tool results are settled at the closest assistant above them (their window, `pairToolCalls`): a
    /// result shows when that assistant keeps its call; the assistant shows unless it holds only calls and none of them
    /// is answered below it.
    /// - Parameters:
    ///   - path: positions, root first.
    ///   - edits: per target id, the positions of the context edits on the path that are not erased, the latest last.
    func deepestShown(on path: [Int], edits: [String: [Int]]) -> Int {
        var deepest = -1
        // The results below, up to the next assistant down: their depth and call id; and the ids they answer.
        var results: [(depth: Int, callId: String)] = []
        var answered: Set<String> = []
        for depth in path.indices.reversed() {
            let position = path[depth]
            let entry = entries[position]
            guard Self.isInContext(entry), !Self.isSideEntry(entry) else { continue }
            if case .contextEdit = entry.body { continue }
            if entry.message != nil {
                guard var message = lines[position].json["message"] else { continue }
                if let edit = edits[entry.id]?.last {
                    guard let replacement = replacementContent(of: entries[edit]) else { continue }
                    message = Self.applying(replacement, to: message)
                }
                switch message["role"]?.stringValue {
                case "toolResult":
                    let callId = message["toolCallId"]?.stringValue
                    results.append((depth, callId ?? ""))
                    if let callId { answered.insert(callId) }
                    continue
                case "assistant":
                    var hollow = false
                    var kept: Set<String> = []
                    if let content = message["content"]?.arrayValue {
                        if Self.isCallOnly(message), !content.contains(where: { answered.contains($0["id"]?.stringValue ?? "") }) {
                            hollow = true
                        } else {
                            for block in content where block["type"]?.stringValue == "toolCall" {
                                let id = block["id"]?.stringValue ?? ""
                                if answered.contains(id) { kept.insert(id) }
                            }
                        }
                    }
                    for result in results where kept.contains(result.callId) {
                        deepest = max(deepest, result.depth)
                    }
                    if !hollow { deepest = max(deepest, depth) }
                    if deepest >= 0 { return deepest }
                    // A hollow reply: the results above it are in the window of the next assistant up.
                    results.removeAll()
                    answered.removeAll()
                    continue
                default:
                    break
                }
            }
            // Shown on any branch: an entry that is not a message, or a message that is neither a reply nor a result.
            deepest = max(deepest, depth)
            if results.isEmpty { return deepest }
        }
        // Results with no assistant above them answer nothing.
        return deepest
    }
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
        (versionIndexes[replyId] ?? []).map { entries[$0] }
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
        /// Entry IDs on the active path strictly after the latest valid compaction (or all entry IDs on the path when
        /// there is no valid compaction). Excludes the compaction entry itself and kept-tail entries from before it.
        public let postCompactionEntryIds: Set<String>
        /// Entry IDs in the active projection scope that are at or after an erased model-visible context entry
        /// (`message`, `customMessage`, `branchSummary`, `contextEdit`, or `flowdown.compaction`). Used to invalidate
        /// stale pre-erasure provider usage anchors.
        public let entryIdsAfterErasure: Set<String>

        public var messages: [ConversationJSON] { entries.flatMap(\.messages) }
        public func agentMessages() -> [PIAgentMessage] {
            messages.compactMap { try? ConversationJSONCoding.decode(PIAgentMessage.self, from: $0) }
        }
    }

    public func projection() -> Projection { projection(leafId: activeLeafId) }

    public func projection(leafId: String?) -> Projection {
        let path = path(to: leafId)
        let settings = Self.contextSettings(path)
        let latestCompactionIndex = Self.latestValidCompactionIndex(on: path)
        let activeCompactionId = latestCompactionIndex.map { path[$0].id }
        let postCompactionEntryIds: Set<String> = if let latestCompactionIndex {
            Set(path[(latestCompactionIndex + 1)...].map(\.id))
        } else {
            Set(path.map(\.id))
        }
        let unfilteredContext = Self.unfilteredContextEntries(path, latestCompactionIndex: latestCompactionIndex)
        var sawErasedContextEntry = false
        var entryIdsAfterErasure: Set<String> = []
        for entry in unfilteredContext {
            if entry.isErased, Self.affectsModelContextWhenErased(entry) {
                sawErasedContextEntry = true
            }
            if sawErasedContextEntry {
                entryIdsAfterErasure.insert(entry.id)
            }
        }
        let contextEntries = unfilteredContext.filter(Self.isInContext)
        let invalidCompactions = path.indices.filter { index in
            guard !path[index].isErased, let compaction = path[index].decodedCompaction else { return false }
            return Self.compactionProblem(compaction, before: path[..<index]) != nil
        }.map { path[$0].id }
        let edits = Self.latestEdits(contextEntries)
        var projected: [(entry: ConversationEntry, messages: [ConversationJSON])] = []
        for entry in contextEntries {
            let isSuppressedCompaction = entry.decodedCompaction != nil && entry.id != activeCompactionId
            projected.append((entry, isSuppressedCompaction ? [] : projectContextEntry(entry, edit: edits[entry.id])))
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
            postCompactionEntryIds: postCompactionEntryIds,
            entryIdsAfterErasure: entryIdsAfterErasure,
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

    /// Index on `path` of the latest non-erased, valid compaction (native pi `compaction` or `flowdown.compaction`).
    static func latestValidCompactionIndex(on path: [ConversationEntry]) -> Int? {
        var compactionIndex: Int?
        for (index, entry) in path.enumerated() where !entry.isErased {
            if let compaction = entry.decodedCompaction, compactionProblem(compaction, before: path[..<index]) == nil {
                compactionIndex = index
            }
        }
        return compactionIndex
    }

    /// Active context entries before filtering out erased entries.
    static func unfilteredContextEntries(_ path: [ConversationEntry], latestCompactionIndex: Int? = nil) -> [ConversationEntry] {
        let resolvedIndex = latestCompactionIndex ?? latestValidCompactionIndex(on: path)
        guard let compactionIndex = resolvedIndex,
              let compaction = path[compactionIndex].decodedCompaction
        else {
            return path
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
        return result
    }

    private static func affectsModelContextWhenErased(_ entry: ConversationEntry) -> Bool {
        if entry.isFlowDownCompaction { return true }
        switch entry.body {
        case .message, .customMessage, .branchSummary, .contextEdit:
            return true
        default:
            return false
        }
    }

    /// pi's `buildContextEntries` on the active path (the latest valid compaction), then erased entries removed except
    /// assistants that keep their tool calls (a native compaction is never erased; `flowdown.compaction` can be).
    static func contextEntries(_ path: [ConversationEntry]) -> [ConversationEntry] {
        unfilteredContextEntries(path).filter(isInContext)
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
        case T.custom:
            guard raw["customType"]?.stringValue == ConversationFileFormat.CustomType.compaction,
                  entry.decodedCompaction != nil,
                  let data = raw["data"]?.objectValue
            else { return [] }
            var messages: [ConversationJSON] = []
            if let system = data["systemMessage"], system != .null, system != .bool(false) { messages.append(system) }
            if let summary = data["summary"]?.stringValue, !summary.isEmpty {
                messages.append(.object([
                    "role": .string("compactionSummary"), "summary": .string(summary),
                    "tokensBefore": data["tokensBefore"] ?? .null, "timestamp": timestamp,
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
        shownEntries(on: path(to: leafId ?? activeLeafId)).map { entry, message in
            DisplayItem(entry: entry, message: message.flatMap { try? ConversationJSONCoding.decode(PIAgentMessage.self, from: $0) })
        }
    }

    /// The view's rule on a path, before decoding: the entries shown, with the message each shows (raw JSON, latest
    /// edit applied, tool calls paired) or nil for an entry that is not a message.
    func shownEntries(on fullPath: [ConversationEntry]) -> [(entry: ConversationEntry, message: ConversationJSON?)] {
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
        var shown: [(entry: ConversationEntry, message: ConversationJSON?)] = []
        for (entry, messages) in zip(path, paired) {
            if entry.message != nil {
                guard let message = messages.first else { continue }
                shown.append((entry, message))
            } else {
                shown.append((entry, nil))
            }
        }
        return shown
    }
}
