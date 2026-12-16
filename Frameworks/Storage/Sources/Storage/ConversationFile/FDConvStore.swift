import Foundation

/// The 6.0 path's file store for one conversation: its `.fdconv` package, the file's parsed contents and its tree, and
/// every write to it (component C1 of the step 2 design).
///
/// One writer per package: the session manager hands out one store per conversation and uses it from one place at a
/// time (no file coordination until iCloud, step 3). The store keeps the file and its tree in step: every write goes to
/// the file first, then into memory.
///
/// Writing rules (mapping v4 / v6):
/// - A new record's timestamp is `max(now, latest in the file + 1 ms, parent + 1 ms)`, so the newest record is always
///   the latest in the file and never earlier than its parent.
/// - After every write, when the file's last line is not on the active branch (compared as `ConversationTree`
///   describes: the paths without erased and side entries), a `flowdown.select` record is appended under the active
///   leaf, so pi opens the file on the same branch as FlowDown. A turn that writes a reply with tool calls before
///   their results defers this to the end of the turn (`append(_:keepingLastLineOnActiveBranch:)`): in between, the
///   reply holds only unanswered calls, which the tree leaves out as hollow, and a select then would open a branch
///   beside it.
///
/// The database is only read, once: the first open of a conversation that has no package yet converts its rows
/// (`LegacyConversationConverter`) and leaves them as they are. New records go to the file only.
public final class FDConvStore {
    public enum StoreError: Error, Equatable, CustomStringConvertible {
        /// The conversation was removed in the database: it gets a deletion marker, not a package.
        case conversationDeleted(String)
        /// The package's file holds another conversation.
        case sessionMismatch(existing: String?, expected: String)
        /// No entry with this id in the file (or, for a parent, earlier in the same write).
        case unknownEntry(String)
        /// Not an assistant record with `stopReason` "aborted" that is still there.
        case notAnInterruptedReply(String)
        /// Records other than selects and side entries hang below the interrupted reply: replacing it would leave them
        /// under an erased record.
        case interruptedReplyContinued(String)
        /// The store was closed (its conversation is being deleted): nothing more is written.
        case closed(String)
        /// Not a message that can be edited (a user or assistant message on the active branch).
        case notEditable(String)

        public var description: String {
            switch self {
            case let .conversationDeleted(id): "conversation \(id) was deleted"
            case let .sessionMismatch(existing, expected): "the package holds conversation \(existing ?? "<no header>"), not \(expected)"
            case let .unknownEntry(id): "no entry \(id) in the conversation file"
            case let .notAnInterruptedReply(id): "entry \(id) is not an interrupted reply"
            case let .interruptedReplyContinued(id): "the conversation continues below the interrupted reply \(id)"
            case let .closed(id): "the file of conversation \(id) is closed"
            case let .notEditable(id): "entry \(id) is not a message that can be edited"
            }
        }
    }

    /// A record to write. The store sets its timestamp.
    public struct Record: Sendable {
        public var id: String
        public var parentId: String?
        public var fd: EntryFD?
        public var body: ConversationEntryBody

        public init(id: String = FDConvStore.newId(), parentId: String?, fd: EntryFD? = nil, body: ConversationEntryBody) {
            self.id = id
            self.parentId = parentId
            self.fd = fd
            self.body = body
        }
    }

    public static let interruptedStopReason = "aborted"

    /// Lowercased, as the file header holds it.
    public let conversationId: String
    public let packageURL: URL
    public var jsonlURL: URL { ConversationPackage.jsonlURL(package: packageURL) }
    public private(set) var contents: ConversationFileContents
    public private(set) var tree: ConversationTree
    public var activeLeafId: String? { tree.activeLeafId }
    /// Closed (`close()`): every write throws `StoreError.closed`.
    public private(set) var isClosed = false

    /// The lines whose entry decodes, and those entries (what the tree is built from), kept beside `contents`.
    private var treeLines: [ConversationLine] = []
    private var treeEntries: [ConversationEntry] = []
    private var latestMilliseconds: Int64?
    private let now: () -> Date

    /// A new record id: a lowercase UUID.
    public static func newId() -> String { UUID().uuidString.lowercased() }

    /// `Application Support/Conversations/`. Step 3 moves the root to iCloud.
    public static func defaultRoot() throws -> URL {
        try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("Conversations", isDirectory: true)
    }

    /// Where the package of a conversation goes under `root` (named after its creation time, see `ConversationPackage`).
    public static func packageURL(conversationId: String, creation: Date, root: URL) -> URL {
        ConversationPackage.packageURL(root: root, conversationId: conversationId.lowercased(), creationMilliseconds: ConversationTimestamp.milliseconds(of: creation))
    }

    /// Whether the conversation has a package under `root` already (it was opened on the 6.0 path before).
    public static func hasPackage(conversationId: String, creation: Date, root: URL) -> Bool {
        FileManager.default.fileExists(atPath: ConversationPackage.jsonlURL(package: packageURL(conversationId: conversationId, creation: creation, root: root)).path)
    }

    /// A store for a package that exists but cannot be opened: empty and closed (every write throws `closed`), so nothing
    /// is written over the file and nothing else stands in for it.
    public static func unavailable(conversationId: String, packageURL: URL) -> FDConvStore {
        let store = FDConvStore(conversationId: conversationId.lowercased(), packageURL: packageURL, data: Data(), now: { Date() })
        store.close()
        return store
    }

    private convenience init(conversationId: String, packageURL: URL, data: Data, now: @escaping () -> Date) {
        self.init(conversationId: conversationId, packageURL: packageURL, contents: .parse(data), now: now)
    }

    private init(conversationId: String, packageURL: URL, contents: ConversationFileContents, now: @escaping () -> Date) {
        self.conversationId = conversationId
        self.packageURL = packageURL
        self.now = now
        self.contents = ConversationFileContents(header: nil, lines: [])
        tree = ConversationTree(contents: self.contents)
        load(contents)
    }

    /// Opens a conversation's package under `root`. When there is none yet: converted from the conversation's database
    /// rows when `storage` has the conversation (its first open on the 6.0 path; the rows are only read), otherwise a
    /// new file holding just its header.
    /// - Parameters:
    ///   - conversationId: the conversation's id as the database holds it.
    ///   - creation: the conversation's creation time; it names the package.
    ///   - localModels: on-device model ids and their names, for the conversion (`legacyModelLookup`).
    public static func open(
        conversationId: String,
        creation: Date,
        root: URL,
        storage: Storage? = nil,
        localModels: [String: String] = [:],
        now: @escaping () -> Date = { Date() }
    ) throws -> FDConvStore {
        let id = conversationId.lowercased()
        let creationMs = ConversationTimestamp.milliseconds(of: creation)
        var package = ConversationPackage.packageURL(root: root, conversationId: id, creationMilliseconds: creationMs)
        let manager = FileManager.default
        // The package folders this open makes: removed again when it fails, wherever the conversion put them, so the next
        // open starts again; a folder that was there before (attachments without a jsonl, say) stays.
        var made = MadeFolders(root: root)
        do {
            if !manager.fileExists(atPath: ConversationPackage.jsonlURL(package: package).path) {
                if let storage, let snapshot = try storage.legacyConversationSnapshot(identifier: conversationId) {
                    let converted = try LegacyConversationConverter.convert(snapshot, models: storage.legacyModelLookup(localModels: localModels))
                    if converted.isDeleted { throw StoreError.conversationDeleted(id) }
                    let target = root.appendingPathComponent(converted.relativePath, isDirectory: true)
                    made.making(target)
                    try converted.write(toRoot: root)
                    package = target
                } else {
                    made.making(package)
                    let header = PISessionHeader(id: id, timestamp: ConversationTimestamp.string(milliseconds: creationMs))
                    try ConversationPackage.write(jsonl: ConversationFileWriter.newFile(header: header), attachments: [:], to: package)
                }
            }
            // Parsed once: the header check and the store read the same contents.
            let contents = try ConversationFileContents.parse(Data(contentsOf: ConversationPackage.jsonlURL(package: package)))
            if let header = contents.header?.id, header != id { throw StoreError.sessionMismatch(existing: header, expected: id) }
            return FDConvStore(conversationId: id, packageURL: package, contents: contents, now: now)
        } catch {
            made.remove()
            throw error
        }
    }

    /// The folders an open makes for a package under the root, to remove again when it fails: the package folder, and
    /// the month and day folders made for it (`yyyy-MM/yyyy-MM-dd`), which go when nothing else is in them, so a failed
    /// first open leaves no empty folder behind (review of commit 8, L6). The root stays, and a folder that was there.
    struct MadeFolders {
        let root: URL
        private(set) var packages: [URL] = []
        /// Deepest first.
        private(set) var parents: [URL] = []

        /// `folder` is about to be made (with the folders above it), unless it is there already.
        mutating func making(_ folder: URL) {
            let manager = FileManager.default
            guard !manager.fileExists(atPath: folder.path) else { return }
            packages.append(folder)
            let top = root.standardizedFileURL.path + "/"
            var parent = folder.standardizedFileURL.deletingLastPathComponent()
            while parent.path.hasPrefix(top), !manager.fileExists(atPath: parent.path) {
                parents.append(parent)
                parent = parent.deletingLastPathComponent()
            }
        }

        /// Removes the package folders with what is in them, then the month and day folders when they are empty (`rmdir`):
        /// another package made there meanwhile stays.
        func remove() {
            for folder in packages { try? FileManager.default.removeItem(at: folder) }
            for folder in parents { _ = rmdir(folder.path) }
        }
    }

    // MARK: Writing

    /// Appends records in order (a record may hang on one written before it in the same call), then keeps the last
    /// line on the active branch unless told not to (a turn in progress, see the type's notes; it calls
    /// `keepLastLineOnActiveBranch()` when it ends). Returns the entries as written.
    @discardableResult
    public func append(_ records: [Record], keepingLastLineOnActiveBranch: Bool = true) throws -> [ConversationEntry] {
        let written = try write(records)
        if keepingLastLineOnActiveBranch { try keepLastLineOnActiveBranch() }
        return written
    }

    @discardableResult
    public func append(_ record: Record, keepingLastLineOnActiveBranch: Bool = true) throws -> ConversationEntry {
        try append([record], keepingLastLineOnActiveBranch: keepingLastLineOnActiveBranch)[0]
    }

    /// The step 1 rule for writers: when pi would open the file somewhere else (its last line, without erased and side
    /// entries, is not on FlowDown's active branch), a select record under the active leaf. Every write here applies it;
    /// a turn that deferred it calls this when it ends.
    public func keepLastLineOnActiveBranch() throws {
        guard let leaf = tree.activeLeafId else { return }
        func shown(_ path: [ConversationEntry]) -> [String] {
            path.filter { !$0.isErased && !ConversationTree.isSideEntry($0) }.map(\.id)
        }
        guard shown(tree.path(to: contents.lines.last?.id)) != shown(tree.activePath) else { return }
        try write([Self.select(under: leaf)])
    }

    /// Opens the branch that ends at `leafId` (a leaf from `ConversationTree.branches(at:)` or `leafId(below:)`): a
    /// `flowdown.select` record under it, unless it is the active leaf already.
    public func select(leaf leafId: String) throws {
        guard tree.entry(id: leafId) != nil else { throw StoreError.unknownEntry(leafId) }
        if tree.activeLeafId != leafId { try write([Self.select(under: leafId)]) }
        try keepLastLineOnActiveBranch()
    }

    /// Erases entries in place (`ConversationErasure`): the file is rewritten with their content gone. An assistant
    /// that called tools keeps its calls (and so its results stay answered) unless `dropToolCalls` holds its id. The
    /// selects and context edits they leave pointing at nothing go too (`pointersLeft(erasing:)`).
    public func erase(_ ids: Set<String>, dropToolCalls: Set<String> = []) throws {
        try eraseInFile(ids.union(pointersLeft(erasing: ids)), dropToolCalls: dropToolCalls)
        try keepLastLineOnActiveBranch()
    }

    /// The selects and context edits erasing `ids` leaves pointing at nothing, not erased yet. Both are written under the
    /// active leaf and show nothing themselves (a select opens a branch, an edit changes how a message above it shows), and
    /// the active leaf can be either, so they hang in chains under a reply: "Use This Version" on another reply, an Edit,
    /// Edit Thinking or Rewrite, and a delete elsewhere each write one under the one before. Left behind when the reply
    /// is erased, the last of the chain is the newest entry of a branch that shows nothing: the turn opens there with no
    /// reply and no switcher, and the next message goes there, beside the replies left (review of commit 8, S1; of
    /// commit 9, H-1). Taken:
    /// - every edit of an erased record (wherever it hangs, below its target): it edits nothing any more, and an erased
    ///   reply that keeps its tool calls would show the edited text again;
    /// - every select below an erased record, found walking down through selects and edits only: it opens a branch that
    ///   is gone;
    /// - every edit found that way whose target was erased before.
    /// An edit of a message that stays is kept: that message still shows it on the branch (an earlier message edited,
    /// then the last reply deleted, still shows the edit, as on today's path). Where such an edit is all that is left
    /// below the erased records, it shows nothing of its own, so it opens no branch (`ConversationTree.branches(at:)`),
    /// and the turn opens on a reply left.
    ///
    /// The walk starts at the erased records that are neither a select nor an edit (review of commit 10, M-A): an edit
    /// of an erased message hangs where the active leaf was when it was made, often on a branch that stays (an earlier
    /// reply edited while a later reply showed), and a select below it opens that branch, which is not gone. The edit
    /// goes; the select stays, and its branch stays the one shown. A select or an edit erased with a record is reached
    /// from that record.
    func pointersLeft(erasing ids: Set<String>) -> Set<String> {
        var gone = ids
        for entry in tree.entries {
            guard let current = tree.entry(id: entry.id), !current.isErased, !gone.contains(current.id),
                  case let .contextEdit(targetId, _) = current.body, ids.contains(targetId)
            else { continue }
            gone.insert(current.id)
        }
        var seen = ids
        var frontier = Array(ids).filter { id in tree.entry(id: id).map { !Self.isSelect($0) && !Self.isContextEdit($0) } ?? false }
        while let id = frontier.popLast() {
            for child in tree.children(of: id) where seen.insert(child.id).inserted {
                if Self.isSelect(child) {
                    gone.insert(child.id)
                } else if case let .contextEdit(targetId, _) = child.body {
                    if tree.entry(id: targetId)?.isErased == true { gone.insert(child.id) }
                } else {
                    continue
                }
                frontier.append(child.id)
            }
        }
        return gone.subtracting(ids).filter { tree.entry(id: $0)?.isErased == false }
    }

    /// The records erasing `ids` would leave with nothing below them to show: the selects and context edits left pointing
    /// at nothing (`pointersLeft(erasing:)`), the tool steps and hints of a deleted reply left as all its version shows
    /// beside another version (`versionLeftBehind(erasing:)`), the hints left at the end of a deleted reply's branch beside
    /// another reply (`hintsLeftBehind(erasing:)`), and, up from each erased record (through records erased before), the
    /// system records a turn wrote for itself (the sections or tools that changed before its reply, `isTurnSystemRecord`)
    /// that keep no live entry below. A retry writes one when the sections changed, under the message beside the other
    /// replies: left behind, it would be the newest branch there and the turn would open on it, showing no reply and no
    /// switcher (commit 7 retest, A1). A system record with a message or a reply live below it stays, as do the records
    /// above it; a select or an edit below it keeps nothing (an Edit or a Rewrite of the reply, then its delete, left the
    /// turn empty: review of commit 9, H-1), nor does a hint taken with the reply. The walk goes on up past a record
    /// erased before ("delete this and after" erases the hints shown right before the record first: review of commit 10,
    /// H-A). A system prompt (a system record with text: the conversation's base prompt, written once as it is made, or
    /// one converted from the database) is never taken: no later turn writes it again, so every later request would go
    /// out without it (review of commit 8, H1). A tool step taken is erased with its calls (`erase`'s `dropToolCalls`),
    /// as its results go with it.
    public func recordsLeftBehind(erasing ids: Set<String>) -> Set<String> {
        let erasing = ids.union(versionLeftBehind(erasing: ids))
        var gone = erasing.union(hintsLeftBehind(erasing: erasing))
        /// Whether something live hangs below `id` once `gone` is erased (a side entry, a select or a context edit shows
        /// nothing; what hangs below an erased record still counts).
        func keepsSomething(_ id: String, seen: inout Set<String>) -> Bool {
            for child in tree.children(of: id) where seen.insert(child.id).inserted {
                let shows = !gone.contains(child.id) && !ConversationTree.isSideEntry(child) && !Self.isSelect(child) && !Self.isContextEdit(child)
                    && ConversationTree.isInContext(child)
                if shows || keepsSomething(child.id, seen: &seen) { return true }
            }
            return false
        }
        var frontier = Array(gone)
        var walked: Set<String> = []
        while let id = frontier.popLast() {
            guard let parentId = tree.entry(id: id)?.parentId, !gone.contains(parentId), walked.insert(parentId).inserted,
                  let parent = tree.entry(id: parentId)
            else { continue }
            if parent.isErased {
                frontier.append(parentId)
                continue
            }
            guard Self.isTurnSystemRecord(parent) else { continue }
            var seen: Set<String> = []
            guard !keepsSomething(parentId, seen: &seen) else { continue }
            gone.insert(parentId)
            frontier.append(parentId)
        }
        return gone.union(pointersLeft(erasing: gone)).subtracting(ids)
    }

    /// The hints a deleted reply leaves at the end of its branch when another reply of its turn is there to open (review
    /// of commit 10, L-1). A hint (`flowdown.hint`: a stop, the tool round limit, a model that cannot run, a failure of
    /// Private Cloud Compute) is written under the turn's last record, so a reply stopped mid-stream has the stop hint
    /// below it. Deleting a retried reply left that hint as all its branch showed: the newest branch below the message,
    /// the turn opened on it with no reply and no switcher, and the reply before the retry could not be reached. Taken:
    /// the hints below an erased reply, found walking down through hints, selects and edits, when nothing else below them
    /// shows (no message: a message written after the hint keeps it, as the hint row before it stays today) and the fork
    /// above the reply (past erased records, selects, edits and turn system records) has another branch that shows
    /// something. A reply that is the only one of its turn keeps its hints, as today's path keeps the hint rows after a
    /// deleted message; so does a reply that keeps its tool calls (it still shows), and a user message: a hint under a
    /// message nothing replied to (a stop before the reply, a failure) is that turn's own outcome, as today.
    func hintsLeftBehind(erasing ids: Set<String>) -> Set<String> {
        var taken: Set<String> = []
        for id in ids {
            guard let entry = tree.entry(id: id), !entry.isErased, case let .message(.assistant(reply)) = entry.body,
                  !reply.content.contains(where: { if case .toolCall = $0 { true } else { false } })
            else { continue }
            var hints: [String] = []
            var keeps = false
            var seen: Set<String> = [id]
            var frontier = [id]
            while !keeps, let current = frontier.popLast() {
                for child in tree.children(of: current) where !ids.contains(child.id) && seen.insert(child.id).inserted {
                    if Self.isHint(child), !child.isErased {
                        hints.append(child.id)
                    } else if !Self.isSelect(child), !Self.isContextEdit(child), !ConversationTree.isSideEntry(child), ConversationTree.isInContext(child) {
                        keeps = true
                        break
                    }
                    frontier.append(child.id)
                }
            }
            guard !keeps, !hints.isEmpty, hasAnotherBranch(beside: id, erasing: ids) else { continue }
            taken.formUnion(hints)
        }
        return taken
    }

    /// What a deleted reply leaves of its version above it, when another version of its turn is there to open (review of
    /// commit 11, M-1). Everything a version has from the fork down is its own: the system record a retry writes, the
    /// prompt cache's hint a retry writes before its request (tools switched on, say: "the available tools changed"), the
    /// steps of a reply that used tools (its calls, a reply that only calls tools, their results, one round or more), and
    /// the reply's text last; only the text has a row the user can delete. Deleting the text of a retried reply left the
    /// rest as all its branch showed: the turn opened on the hint and the tool rows with no reply and no switcher, the
    /// reply before the retry could not be reached, and the next message went on below the results, the model still
    /// seeing the calls. Taken, as the hints of L-1: the version's tool steps (`isToolStep`: replies that only call tools,
    /// their results, the messages holding a tool's files, legacy steps) and hints from the erased reply (one with no
    /// calls of its own) up to the fork, the closest record above that shows something else (the turn's message), with
    /// the hints below them (a stop), when only those and records that show nothing (selects, edits, the turn's system
    /// record, which `recordsLeftBehind` then takes) are on the way up, nothing else below them shows (a message the user
    /// wrote below: the conversation went on), and the fork has another branch that shows something. A turn with one
    /// version keeps its tool rows and hints, as today, and so does a version whose reply before the calls has text (it
    /// still shows, with the switcher).
    func versionLeftBehind(erasing ids: Set<String>) -> Set<String> {
        var taken: Set<String> = []
        for id in ids {
            guard let entry = tree.entry(id: id), !entry.isErased, case let .message(.assistant(reply)) = entry.body,
                  !reply.content.contains(where: { if case .toolCall = $0 { true } else { false } })
            else { continue }
            var way: Set<String> = [id]
            var steps: [String] = []
            var hints: [String] = []
            var top = id
            var fork: String?
            var current = entry.parentId
            while let parentId = current, let parent = tree.entry(id: parentId), way.insert(parentId).inserted {
                if Self.isToolStep(parent) {
                    if !ids.contains(parentId) { steps.append(parentId) }
                } else if Self.isHint(parent), !parent.isErased {
                    if !ids.contains(parentId) { hints.append(parentId) }
                } else if !ids.contains(parentId), Self.shows(parent) {
                    way.remove(parentId)
                    fork = parentId
                    break
                }
                top = parentId
                current = parent.parentId
            }
            guard !steps.isEmpty || !hints.isEmpty else { continue }
            // Below the version: what shows besides the steps and the records erased, the hints apart.
            var keeps = false
            var seen: Set<String> = [top]
            var frontier = [top]
            while !keeps, let current = frontier.popLast() {
                for child in tree.children(of: current) where seen.insert(child.id).inserted {
                    frontier.append(child.id)
                    guard !way.contains(child.id), !ids.contains(child.id), ConversationTree.isInContext(child) else { continue }
                    if Self.isHint(child) {
                        hints.append(child.id)
                    } else if !Self.isSelect(child), !Self.isContextEdit(child), !ConversationTree.isSideEntry(child) {
                        keeps = true
                        break
                    }
                }
            }
            let branches = fork.map { tree.branches(at: $0) } ?? tree.rootBranches()
            guard !keeps, branches.contains(where: { $0.entryId != top }) else { continue }
            taken.formUnion(steps)
            taken.formUnion(hints)
        }
        return taken
    }

    /// A record that is one step of a reply's use of tools, with no row of its own the user can delete: a reply (in the
    /// conversation, an erased one keeping its calls included) that calls tools with no text, thinking or placeholder, a
    /// tool's result, a message holding a tool's files, or a legacy step.
    static func isToolStep(_ entry: ConversationEntry) -> Bool {
        guard ConversationTree.isInContext(entry) else { return false }
        switch entry.body {
        case let .message(.assistant(reply)):
            let calls = reply.content.contains { if case .toolCall = $0 { true } else { false } }
            return calls && FDConvDisplayRows.texts(reply.content).isEmpty && FDConvDisplayRows.thinkingText(reply.content).isEmpty
                && reply.fd?.placeholder == nil
        case .message(.toolResult):
            return true
        case let .message(.user(user)):
            return user.fd?.attachmentHolder == true
        case let .custom(customType, _):
            return customType == ConversationFileFormat.CustomType.legacyStep
        default:
            return false
        }
    }

    /// Whether the fork above `id` (the closest record above it that shows something, `shownAncestor`; the roots when
    /// there is none) has a branch that shows something besides the one `id` is on.
    func hasAnotherBranch(beside id: String, erasing ids: Set<String>) -> Bool {
        var child = id
        var seen: Set<String> = [id]
        var current = tree.entry(id: id)?.parentId
        while let parentId = current, seen.insert(parentId).inserted, let parent = tree.entry(id: parentId), ids.contains(parentId) || !Self.shows(parent) {
            child = parentId
            current = parent.parentId
        }
        let branches = current.map { tree.branches(at: $0) } ?? tree.rootBranches()
        return branches.contains { $0.entryId != child }
    }

    /// The closest record above `id` that shows something (`shows`), past those that show nothing; nil when there is none.
    func shownAncestor(of id: String) -> String? {
        var seen: Set<String> = [id]
        var current = tree.entry(id: id)?.parentId
        while let parentId = current, seen.insert(parentId).inserted, let parent = tree.entry(id: parentId) {
            if Self.shows(parent) { return parentId }
            current = parent.parentId
        }
        return nil
    }

    /// Whether a record shows something of its own in the conversation: not erased (or an erased reply that keeps its
    /// tool calls), and neither a select, a context edit nor a turn's system record.
    static func shows(_ entry: ConversationEntry) -> Bool {
        ConversationTree.isInContext(entry) && !isSelect(entry) && !isContextEdit(entry) && !isTurnSystemRecord(entry)
    }

    /// "Delete this and after" (Ato 5291): erases the record and every entry below it on every branch, tool calls
    /// included, so no branch is left hanging under an erased record. The conversation's own side entries below it
    /// (title `session_info`, `flowdown.meta`) are kept: they describe the conversation, not the branch, and never make
    /// a branch. The records the erase leaves with nothing below them go too (`recordsLeftBehind`): the system record a
    /// retry wrote for the reply erased (review of commit 10, H-A: it stayed, and the turn opened on it, with no reply and
    /// no switcher), and the rest of a retried reply's version (its prompt cache hint, its tool steps with their calls:
    /// review of commit 11, M-1).
    /// Afterwards the active branch ends at the closest record above that shows something (`shownAncestor`: past the
    /// records erased, and the selects, edits and system records a retry writes before its reply, such as the edits of
    /// earlier messages carried to its branch), on through the leaf its remaining branches open at (`leafId(below:)`): a
    /// select record there when another branch would open otherwise. A select under that record itself would make a
    /// branch beside the replies it keeps; one under a record that shows nothing would make a branch of it (the edit a
    /// retry carried to its branch, H-A), so a select goes under a record that shows nothing only when no branch below
    /// the record shows anything (the edits hanging there stay on the branch). The select goes under the leaf below the
    /// anchor, never beside existing children.
    public func eraseSubtree(from recordId: String) throws {
        guard tree.entry(id: recordId) != nil else { throw StoreError.unknownEntry(recordId) }
        let ids = Set(subtree(of: recordId).filter { $0.id == recordId || !Self.describesConversation($0) }.map(\.id))
        let erased = ids.union(recordsLeftBehind(erasing: ids))
        try eraseInFile(erased, dropToolCalls: erased)
        if let anchor = shownAncestor(of: recordId) {
            let leaf = tree.leafId(below: anchor) ?? anchor
            if tree.activeLeafId != leaf { try write([Self.select(under: leaf)]) }
        }
        try keepLastLineOnActiveBranch()
    }

    /// Writes the reply received so far when it stops early (background, stop, error): one assistant record with
    /// `stopReason` "aborted" and its content exactly as given.
    @discardableResult
    public func appendInterruptedReply(_ reply: PIAssistantMessage, parentId: String?, id: String = FDConvStore.newId()) throws -> ConversationEntry {
        var message = reply
        message.stopReason = Self.interruptedStopReason
        return try append(Record(id: id, parentId: parentId, body: .message(.assistant(message))))
    }

    /// The same reply, completed after all: the interrupted record is erased in place (with any select under it) and
    /// the complete reply written at the same parent, so there is one reply and no extra branch.
    @discardableResult
    public func replaceInterruptedReply(_ interruptedId: String, with reply: PIAssistantMessage, id: String = FDConvStore.newId()) throws -> ConversationEntry {
        guard let interrupted = tree.entry(id: interruptedId), !interrupted.isErased,
              case let .message(.assistant(message)) = interrupted.body, message.stopReason == Self.interruptedStopReason
        else { throw StoreError.notAnInterruptedReply(interruptedId) }
        let below = subtree(of: interruptedId).dropFirst()
        guard below.allSatisfy({ ConversationTree.isSideEntry($0) || Self.isSelect($0) }) else {
            throw StoreError.interruptedReplyContinued(interruptedId)
        }
        let ids = Set([interruptedId] + below.filter { !Self.describesConversation($0) }.map(\.id))
        try eraseInFile(ids, dropToolCalls: [interruptedId])
        let written = try write([Record(id: id, parentId: interrupted.parentId, body: .message(.assistant(reply)))])
        try keepLastLineOnActiveBranch()
        return written[0]
    }

    // MARK: Reply Draft

    /// The reply being received, kept beside the file while it streams so that a crash keeps what arrived (commit 7
    /// retest, A2). The session writes it at most every couple of seconds and as the app goes to the background, and
    /// removes it once the reply is in the file (finished, stopped, failed or dropped). A draft a process that is gone
    /// left behind becomes, on the next open, the record a stopped reply gets (`appendInterruptedReply`), written once
    /// (`recoverReplyDraft`).
    public struct ReplyDraft: Codable, Hashable, Sendable {
        /// The record the reply goes under.
        public var parentId: String?
        /// The id its record gets.
        public var id: String
        /// The interrupted record written for the reply as the app went to the background: the draft replaces it.
        public var interruptedId: String?
        /// The interrupted record `interruptedId` replaces as it is written (the app went to the background again). The
        /// draft names both before that write: a crash in between leaves this one in the file, which the draft then
        /// replaces, so the reply is kept once (review of commit 8, L2).
        public var previousInterruptedId: String?
        /// What arrived so far, as its interrupted record holds it.
        public var reply: PIAssistantMessage
        /// The process that wrote it (`FDConvStore.launchId`): a draft of the running process belongs to a reply that is
        /// still streaming, and is never recovered.
        public var launchId: String

        public init(
            parentId: String?, id: String, interruptedId: String?, previousInterruptedId: String? = nil, reply: PIAssistantMessage,
            launchId: String = FDConvStore.launchId,
        ) {
            self.parentId = parentId
            self.id = id
            self.interruptedId = interruptedId
            self.previousInterruptedId = previousInterruptedId
            self.reply = reply
            self.launchId = launchId
        }
    }

    /// This process, in the drafts it writes.
    public static let launchId = UUID().uuidString.lowercased()
    /// In the package, hidden: it is not part of the conversation and never synced as one.
    public static let replyDraftFileName = ".reply-draft.json"
    public var replyDraftURL: URL { packageURL.appendingPathComponent(Self.replyDraftFileName, isDirectory: false) }

    /// Writes the draft over the one before it, whole (atomically).
    public func writeReplyDraft(_ draft: ReplyDraft) throws {
        guard !isClosed else { throw StoreError.closed(conversationId) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(draft).write(to: replyDraftURL, options: .atomic)
    }

    /// The draft in the package, nil when there is none or it cannot be read.
    public func readReplyDraft() -> ReplyDraft? {
        guard let data = try? Data(contentsOf: replyDraftURL) else { return nil }
        return try? JSONDecoder().decode(ReplyDraft.self, from: data)
    }

    public func removeReplyDraft() {
        let manager = FileManager.default
        guard manager.fileExists(atPath: replyDraftURL.path) else { return }
        try? manager.removeItem(at: replyDraftURL)
    }

    /// A draft left behind by a process that is gone (a crash mid-reply) written as the reply's interrupted record, in
    /// place of the one written as the app went to the background when there is one (`interruptedId`, or the one it was
    /// about to replace when the app stopped before it was written, `previousInterruptedId`), then removed. Nothing is
    /// written when the reply's record is in the file already, when nothing had arrived, or when the record it goes under
    /// is gone; the draft is removed then too. A draft that cannot be read is removed; one that cannot be written stays for
    /// the next open. Returns the record written.
    @discardableResult
    public func recoverReplyDraft() throws -> ConversationEntry? {
        guard !isClosed, FileManager.default.fileExists(atPath: replyDraftURL.path) else { return nil }
        guard let draft = readReplyDraft() else {
            removeReplyDraft()
            return nil
        }
        guard draft.launchId != Self.launchId else { return nil }
        func live(_ id: String?) -> ConversationEntry? { id.flatMap { tree.entry(id: $0) }.flatMap { $0.isErased ? nil : $0 } }
        func interrupted(_ id: String?) -> ConversationEntry? {
            guard let entry = live(id), case let .message(.assistant(message)) = entry.body, message.stopReason == Self.interruptedStopReason else { return nil }
            return entry
        }
        let received = draft.reply.content.contains {
            switch $0 {
            case let .text(text): !text.text.isEmpty
            case let .thinking(thinking): !thinking.thinking.isEmpty
            default: false
            }
        }
        var written: ConversationEntry?
        if tree.entry(id: draft.id) == nil, received {
            if let interrupted = interrupted(draft.interruptedId) ?? interrupted(draft.previousInterruptedId) {
                do { written = try replaceInterruptedReply(interrupted.id, with: draft.reply, id: draft.id) } catch StoreError.interruptedReplyContinued(_) {}
            } else if draft.parentId == nil || live(draft.parentId) != nil {
                written = try appendInterruptedReply(draft.reply, parentId: draft.parentId, id: draft.id)
            }
        }
        removeReplyDraft()
        return written
    }

    // MARK: Attachments

    /// Puts bytes into the package's `attachments/` under their content name (`ConversationAttachmentFile.fileName`),
    /// unless a file of that name is there already, and returns the name for a block's `fd.file`. Empty bytes store
    /// nothing and give nil, as the converter leaves out an empty file.
    @discardableResult
    public func storeAttachment(_ data: Data, type: ConversationAttachmentFile.FileType) throws -> String? {
        guard !isClosed else { throw StoreError.closed(conversationId) }
        guard !data.isEmpty else { return nil }
        let name = ConversationAttachmentFile.fileName(for: data, type: type)
        let url = ConversationPackage.attachmentURL(package: packageURL, fileName: name)
        let manager = FileManager.default
        if !manager.fileExists(atPath: url.path) {
            try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
        }
        return name
    }

    /// The bytes of an attachment file of the package; nil when there is none.
    public func attachmentData(_ fileName: String) -> Data? {
        guard !fileName.isEmpty, !fileName.contains("/") else { return nil }
        return try? Data(contentsOf: ConversationPackage.attachmentURL(package: packageURL, fileName: fileName))
    }

    // MARK: Content Edits

    /// "Edit" without sending again (mapping v2 section 6): a `context_edit` record under the active leaf whose
    /// replacement is the message as the branch shows it (its latest edit applied), with its text (the text blocks that
    /// are not attachments or context, as one block where the first was) and/or its thinking replaced. Its other blocks
    /// (attachments, the context it was sent with, tool calls) stay as they are. The view and the model then see the
    /// edited message on this branch and on branches started below it.
    @discardableResult
    public func editMessage(_ entryId: String, text: String? = nil, thinking: String? = nil) throws -> ConversationEntry {
        guard let entry = tree.entry(id: entryId), !entry.isErased, let shown = tree.shownMessage(of: entryId),
              let role = shown["role"]?.stringValue, role == "user" || role == "assistant"
        else { throw StoreError.notEditable(entryId) }
        let raw: [ConversationJSON] = switch shown["content"] {
        case let .string(value)?: [.object(["type": .string("text"), "text": .string(value)])]
        case let .array(blocks)?: blocks
        default: []
        }
        var blocks: [PIContentBlock] = []
        var placedText = false
        var placedThinking = false
        for block in raw {
            let type = block["type"]?.stringValue
            if let text, type == "text", block["fd"]?["kind"] == nil {
                if !placedText { blocks.append(.text(PITextContent(text: text))) }
                placedText = true
            } else if let thinking, type == "thinking" {
                if !placedThinking, !thinking.isEmpty { blocks.append(.thinking(PIThinkingContent(thinking: thinking))) }
                placedThinking = true
            } else {
                blocks.append(.unknown(block))
            }
        }
        if let thinking, !placedThinking, !thinking.isEmpty { blocks.insert(.thinking(PIThinkingContent(thinking: thinking)), at: 0) }
        if let text, !placedText {
            let firstCall = blocks.firstIndex { if case let .unknown(block) = $0 { block["type"]?.stringValue == "toolCall" } else { false } }
            blocks.insert(.text(PITextContent(text: text)), at: role == "assistant" ? (firstCall ?? blocks.count) : blocks.count)
        }
        let edit = Record(parentId: tree.activeLeafId, body: .contextEdit(targetId: entryId, replacement: ConversationContextReplacement(content: .blocks(blocks))))
        return try append(edit)
    }

    /// Starts a branch below `parentId` (an entry on the active branch: retry from a message, a message written again
    /// beside another): the latest context edit of each entry at or above it that the active branch makes below it is
    /// written again under it, so the new branch shows and sends those entries as edited. Returns the record the branch
    /// goes on under: the last edit written, or `parentId` when none was needed.
    @discardableResult
    public func carryEdits(toBranchAt parentId: String?) throws -> String? {
        let path = tree.activePath
        let start = parentId.flatMap { id in path.firstIndex { $0.id == id } } ?? -1
        let above = Set(path.prefix(start + 1).map(\.id))
        var latest: [(targetId: String, replacement: ConversationContextReplacement?)] = []
        for entry in path.dropFirst(start + 1) where !entry.isErased {
            guard case let .contextEdit(targetId, replacement) = entry.body, above.contains(targetId) else { continue }
            latest.removeAll { $0.targetId == targetId }
            latest.append((targetId, replacement))
        }
        guard !latest.isEmpty else { return parentId }
        var records: [Record] = []
        var parent = parentId
        for edit in latest {
            let record = Record(parentId: parent, body: .contextEdit(targetId: edit.targetId, replacement: edit.replacement))
            records.append(record)
            parent = record.id
        }
        // Not kept on the active branch yet: the turn that follows makes the branch.
        try append(records, keepingLastLineOnActiveBranch: false)
        return parent
    }

    // MARK: The Package

    /// Writes a copy of the conversation as the package of another one (Duplicate): the same lines under a header with
    /// the copy's id and creation time, and the same attachment files. Returns the copy's package.
    @discardableResult
    public func duplicate(as copyId: String, creation: Date, root: URL) throws -> URL {
        let id = copyId.lowercased()
        let package = Self.packageURL(conversationId: id, creation: creation, root: root)
        let manager = FileManager.default
        guard !manager.fileExists(atPath: ConversationPackage.jsonlURL(package: package).path) else {
            throw StoreError.sessionMismatch(existing: ConversationFileContents.parse((try? Data(contentsOf: ConversationPackage.jsonlURL(package: package))) ?? Data()).header?.id, expected: id)
        }
        var header: [String: ConversationJSON] = contents.header?.json.objectValue ?? (try? ConversationJSONCoding.encode(PISessionHeader(id: id, timestamp: "")))?.objectValue ?? [:]
        header["id"] = .string(id)
        header["timestamp"] = .string(ConversationTimestamp.string(milliseconds: ConversationTimestamp.milliseconds(of: creation)))
        var copy = contents
        copy.header = ConversationLine(json: .object(header))
        // A copy that fails leaves nothing behind (review item 7 of commit 7): the folder is removed when this made it.
        let existed = manager.fileExists(atPath: package.path)
        do {
            try manager.createDirectory(at: package, withIntermediateDirectories: true)
            let folder = packageURL.appendingPathComponent(ConversationFileFormat.attachmentsDirectoryName, isDirectory: true)
            if manager.fileExists(atPath: folder.path) {
                try manager.copyItem(at: folder, to: package.appendingPathComponent(ConversationFileFormat.attachmentsDirectoryName, isDirectory: true))
            }
            try copy.serialized().write(to: ConversationPackage.jsonlURL(package: package), options: .atomic)
        } catch {
            if !existed { try? manager.removeItem(at: package) }
            throw error
        }
        return package
    }

    /// Every package under `root` (`yyyy-MM/yyyy-MM-dd/<name>.fdconv`).
    public static func packages(root: URL) -> [URL] {
        let manager = FileManager.default
        func folders(_ url: URL) -> [URL] {
            ((try? manager.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? []).filter { !$0.lastPathComponent.hasPrefix(".") }
        }
        return folders(root).flatMap(folders).flatMap(folders).filter { $0.pathExtension == ConversationFileFormat.packageExtension }.sorted { $0.path < $1.path }
    }

    /// The conversation id a package's header names (lowercased), read from its first line; nil when there is none.
    public static func conversationId(ofPackage package: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: ConversationPackage.jsonlURL(package: package)) else { return nil }
        defer { try? handle.close() }
        var head = Data()
        while head.count < 1 << 20, let chunk = try? handle.read(upToCount: 4096), !chunk.isEmpty {
            head.append(chunk)
            if chunk.contains(UInt8(ascii: "\n")) { break }
        }
        let firstLine = head.split(separator: UInt8(ascii: "\n"), maxSplits: 1, omittingEmptySubsequences: false).first.map { Data($0) } ?? Data()
        return ConversationFileContents.parse(firstLine + Data("\n".utf8)).header?.id?.lowercased()
    }

    /// Nothing more is written (the conversation is being deleted): every write throws `StoreError.closed`.
    public func close() { isClosed = true }

    // MARK: Deleting Conversations

    /// A conversation being deleted, as the list of deletions in progress keeps it (`pendingDeletions`): its id and its
    /// package, under the root, and whether its row is known to be deleted.
    public struct PendingDeletion: Codable, Hashable, Sendable {
        /// Lowercased, as the package's header holds it.
        public var conversationId: String
        /// The package's path under the root (`yyyy-MM/yyyy-MM-dd/<name>.fdconv`).
        public var package: String
        /// The row was marked deleted, or the database removed it, before the entry was written (review of commit 9,
        /// L-b): a delete here once the mark went through, and a conversation the database removes for good (a delete
        /// from another device, rows purged; M-1). A delete here lists the conversation before it marks the row, without
        /// this; such an entry alone never has the package removed (the delete may have stopped before the mark), only
        /// with the row marked deleted. In the file only when true, so a list without it reads as before.
        public var marked: Bool

        public init(conversationId: String, package: String, marked: Bool = false) {
            self.conversationId = conversationId.lowercased()
            self.package = package
            self.marked = marked
        }

        private enum CodingKeys: String, CodingKey {
            case conversationId, package, marked
        }

        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            conversationId = try container.decode(String.self, forKey: .conversationId)
            package = try container.decode(String.self, forKey: .package)
            marked = try container.decodeIfPresent(Bool.self, forKey: .marked) ?? false
        }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(conversationId, forKey: .conversationId)
            try container.encode(package, forKey: .package)
            if marked { try container.encode(true, forKey: .marked) }
        }
    }

    /// The list of the conversations being deleted, in a file of its own (review of commit 8, H2): a conversation goes on
    /// it before its row is marked deleted and its package removed, and comes off once the package is gone; the database
    /// lists the conversations whose rows it removes for good (`Storage.listFilesOfDeletedConversations`, review of commit
    /// 9, M-1). A package is removed at launch only when its conversation was deleted on purpose
    /// (`FDConvSession.removeDeletedPackages`): this list says so even after the database lost the row
    /// (`clearDeletedRecords` purges removed rows, a sign-out or an account switch empties the synced tables, a delete
    /// from another device removes the row), where "no row" alone says nothing. Local, like the reply draft: step 3,
    /// which moves the root to iCloud, must keep it out of what syncs.
    public static let pendingDeletionsFileName = ".pending-deletions.json"

    /// The list of the conversations being deleted under `root`.
    public static func pendingDeletionsURL(root: URL) -> URL {
        root.appendingPathComponent(pendingDeletionsFileName, isDirectory: false)
    }

    /// One change of the list at a time in this process (a delete on the main thread, the launch clean-up on a queue, the
    /// database removing rows).
    private static let pendingDeletionsLock = NSLock()

    /// The list in `file`; empty when there is none or it cannot be read now. A list that cannot be decoded is moved
    /// aside first (`readPendingDeletions`).
    public static func pendingDeletions(in file: URL) -> [PendingDeletion] {
        pendingDeletionsLock.withLock {
            do { return try readPendingDeletions(file) } catch {
                Logger.database.errorFile("[KWWK] cannot read the list of conversation files being deleted: \(error)")
                return []
            }
        }
    }

    /// Adds a conversation to the list (written whole, atomically), in place of the entries it had.
    public static func addPendingDeletion(_ deletion: PendingDeletion, in file: URL) throws {
        try addPendingDeletions([deletion], in: file)
    }

    /// Adds conversations to the list in one write, in place of the entries they had. A conversation can come with more
    /// than one package (`Storage.filesOfDeletedConversations`): each is an entry of its own.
    public static func addPendingDeletions(_ deletions: [PendingDeletion], in file: URL) throws {
        guard !deletions.isEmpty else { return }
        try pendingDeletionsLock.withLock {
            var list = try readPendingDeletions(file)
            let ids = Set(deletions.map(\.conversationId))
            list.removeAll { ids.contains($0.conversationId) }
            for deletion in deletions where !list.contains(deletion) {
                list.append(deletion)
            }
            try writePendingDeletions(list, to: file)
        }
    }

    /// Takes a conversation off the list; the file goes once the list is empty.
    public static func removePendingDeletion(conversationId: String, in file: URL) throws {
        try removePendingDeletions(in: file) { $0.conversationId == conversationId.lowercased() }
    }

    /// Takes an entry off the list if the list still holds it as it is (the launch clean-up: a delete may have listed the
    /// conversation again meanwhile).
    public static func removePendingDeletion(_ deletion: PendingDeletion, in file: URL) throws {
        try removePendingDeletions(in: file) { $0 == deletion }
    }

    private static func removePendingDeletions(in file: URL, where matches: (PendingDeletion) -> Bool) throws {
        try pendingDeletionsLock.withLock {
            let list = try readPendingDeletions(file)
            let kept = list.filter { !matches($0) }
            guard kept.count != list.count else { return }
            try writePendingDeletions(kept, to: file)
        }
    }

    /// The list in `file`, empty when there is none. A file that cannot be read now (locked before the first unlock, an
    /// I/O error) throws, so nothing is written over it. One that reads but does not decode is moved aside as
    /// `<name>.corrupt-<milliseconds>-<random>` (review of commit 9, L-b), with an error logged, and the list starts
    /// again empty: its entries are no longer acted on, but they are kept, not written over by the next change. When it
    /// cannot be moved aside, this throws.
    private static func readPendingDeletions(_ file: URL) throws -> [PendingDeletion] {
        let manager = FileManager.default
        guard manager.fileExists(atPath: file.path) else { return [] }
        let data = try Data(contentsOf: file)
        do { return try JSONDecoder().decode([PendingDeletion].self, from: data) } catch {
            let stamp = "\(ConversationTimestamp.milliseconds(of: Date()))-\(UUID().uuidString.prefix(8).lowercased())"
            let aside = file.deletingLastPathComponent().appendingPathComponent("\(file.lastPathComponent).corrupt-\(stamp)", isDirectory: false)
            try manager.moveItem(at: file, to: aside)
            Logger.database.errorFile("[KWWK] the list of conversation files being deleted cannot be decoded (\(error)), moved aside as \(aside.lastPathComponent)")
            return []
        }
    }

    private static func writePendingDeletions(_ list: [PendingDeletion], to file: URL) throws {
        let manager = FileManager.default
        guard !list.isEmpty else {
            if manager.fileExists(atPath: file.path) { try manager.removeItem(at: file) }
            return
        }
        try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(list).write(to: file, options: .atomic)
    }

    /// The package's path under `root`, as the list keeps it; nil when it is not under `root`.
    public static func relativePath(ofPackage package: URL, root: URL) -> String? {
        let top = root.standardizedFileURL.path + "/"
        let path = package.standardizedFileURL.path
        return path.hasPrefix(top) ? String(path.dropFirst(top.count)) : nil
    }

    /// Closes the store and removes its package (deleting the conversation; local only, step 3 adds the deletion marker).
    public func deletePackage() throws {
        close()
        if FileManager.default.fileExists(atPath: packageURL.path) { try FileManager.default.removeItem(at: packageURL) }
    }

    // MARK: Internals

    static func select(under leafId: String) -> Record {
        Record(parentId: leafId, body: .custom(customType: ConversationFileFormat.CustomType.select, data: nil))
    }

    static func isSelect(_ entry: ConversationEntry) -> Bool {
        if case let .custom(customType, _) = entry.body { return customType == ConversationFileFormat.CustomType.select }
        return false
    }

    static func isContextEdit(_ entry: ConversationEntry) -> Bool {
        if case .contextEdit = entry.body { return true }
        return false
    }

    /// A hint (`flowdown.hint`): a note today's path shows as a hint row (a stop, a limit reached, a model that cannot
    /// run).
    static func isHint(_ entry: ConversationEntry) -> Bool {
        if case let .custom(customType, _) = entry.body { return customType == ConversationFileFormat.CustomType.hint }
        return false
    }

    /// A system record a turn wrote for itself (mapping v6): no text, only the sections or the tools that changed before
    /// its request (`sections`, `toolsAdded`, `toolsRemoved`). A system record with text is a system prompt (the
    /// conversation's base prompt, or one converted from the database), and one with neither is not a turn's either.
    public static func isTurnSystemRecord(_ entry: ConversationEntry) -> Bool {
        guard case let .message(.system(system)) = entry.body else { return false }
        let hasText = system.content.blocks.contains { block in
            if case let .text(text) = block { return !text.text.isEmpty }
            return true
        }
        guard !hasText else { return false }
        return !(system.sections ?? [:]).isEmpty || !(system.toolsAdded ?? []).isEmpty || !(system.toolsRemoved ?? []).isEmpty
    }

    /// Side entries about the whole conversation: its title and `flowdown.meta`.
    static func describesConversation(_ entry: ConversationEntry) -> Bool {
        switch entry.body {
        case .sessionInfo: true
        case let .custom(customType, _): customType == ConversationFileFormat.CustomType.meta
        default: false
        }
    }

    /// The entry and every entry below it, the entry first.
    func subtree(of id: String) -> [ConversationEntry] {
        guard let root = tree.entry(id: id) else { return [] }
        var result: [ConversationEntry] = []
        var seen: Set<String> = []
        var stack = [root]
        while let entry = stack.popLast() {
            guard seen.insert(entry.id).inserted else { continue }
            result.append(entry)
            stack.append(contentsOf: tree.children(of: entry.id).reversed())
        }
        return result
    }

    /// `max(now, latest in the file + 1 ms, parent + 1 ms)`.
    func nextTimestamp(parentId: String?) -> String {
        var ms = ConversationTimestamp.milliseconds(of: now())
        if let latestMilliseconds { ms = max(ms, latestMilliseconds + 1) }
        if let parentId, let parentMs = tree.line(id: parentId)?.timestampMilliseconds { ms = max(ms, parentMs + 1) }
        return ConversationTimestamp.string(milliseconds: ms)
    }

    /// Appends each record to the file, then to memory, and rebuilds the tree once. A parent written earlier in the
    /// same call is older than the latest time, so the time rule holds without the tree.
    @discardableResult
    private func write(_ records: [Record]) throws -> [ConversationEntry] {
        guard !isClosed else { throw StoreError.closed(conversationId) }
        var written: [ConversationEntry] = []
        var writtenIds: Set<String> = []
        defer { if !written.isEmpty { rebuildTree() } }
        for record in records {
            if let parent = record.parentId, tree.entry(id: parent) == nil, !writtenIds.contains(parent) {
                throw StoreError.unknownEntry(parent)
            }
            let entry = ConversationEntry(id: record.id, parentId: record.parentId, timestamp: nextTimestamp(parentId: record.parentId), fd: record.fd, body: record.body)
            let line = try ConversationLine(encoding: entry)
            try ConversationFileWriter.append(entry, toFileAt: jsonlURL)
            contents.lines.append(line)
            if let decoded = try? line.entry() {
                treeLines.append(line)
                treeEntries.append(decoded)
            }
            if let ms = line.timestampMilliseconds { latestMilliseconds = max(latestMilliseconds ?? ms, ms) }
            written.append(entry)
            writtenIds.insert(entry.id)
        }
        return written
    }

    private func eraseInFile(_ ids: Set<String>, dropToolCalls: Set<String>) throws {
        guard !isClosed else { throw StoreError.closed(conversationId) }
        guard !ids.isEmpty else { return }
        let rev = ConversationTimestamp.milliseconds(of: now())
        let erased = ConversationErasure.erase(ids: ids, rev: rev, in: try Data(contentsOf: jsonlURL), dropToolCalls: dropToolCalls)
        try erased.write(to: jsonlURL, options: .atomic)
        load(erased)
    }

    private func load(_ data: Data) { load(.parse(data)) }

    private func load(_ parsed: ConversationFileContents) {
        contents = parsed
        treeLines = []
        treeEntries = []
        var latest = contents.header?.timestampMilliseconds
        for line in contents.lines {
            if let ms = line.timestampMilliseconds { latest = max(latest ?? ms, ms) }
            guard let entry = try? line.entry() else { continue }
            treeLines.append(line)
            treeEntries.append(entry)
        }
        latestMilliseconds = latest
        rebuildTree()
    }

    private func rebuildTree() {
        tree = ConversationTree(header: contents.header, lines: treeLines, entries: treeEntries)
    }
}
