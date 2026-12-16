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
        var made: [URL] = []
        func making(_ folder: URL) { if !manager.fileExists(atPath: folder.path) { made.append(folder) } }
        do {
            if !manager.fileExists(atPath: ConversationPackage.jsonlURL(package: package).path) {
                if let storage, let snapshot = try storage.legacyConversationSnapshot(identifier: conversationId) {
                    let converted = try LegacyConversationConverter.convert(snapshot, models: storage.legacyModelLookup(localModels: localModels))
                    if converted.isDeleted { throw StoreError.conversationDeleted(id) }
                    let target = root.appendingPathComponent(converted.relativePath, isDirectory: true)
                    making(target)
                    try converted.write(toRoot: root)
                    package = target
                } else {
                    making(package)
                    let header = PISessionHeader(id: id, timestamp: ConversationTimestamp.string(milliseconds: creationMs))
                    try ConversationPackage.write(jsonl: ConversationFileWriter.newFile(header: header), attachments: [:], to: package)
                }
            }
            // Parsed once: the header check and the store read the same contents.
            let contents = try ConversationFileContents.parse(Data(contentsOf: ConversationPackage.jsonlURL(package: package)))
            if let header = contents.header?.id, header != id { throw StoreError.sessionMismatch(existing: header, expected: id) }
            return FDConvStore(conversationId: id, packageURL: package, contents: contents, now: now)
        } catch {
            for folder in made { try? manager.removeItem(at: folder) }
            throw error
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
    /// that called tools keeps its calls (and so its results stay answered) unless `dropToolCalls` holds its id.
    public func erase(_ ids: Set<String>, dropToolCalls: Set<String> = []) throws {
        try eraseInFile(ids, dropToolCalls: dropToolCalls)
        try keepLastLineOnActiveBranch()
    }

    /// The records erasing `ids` would leave with nothing below them to show: the select records under an erased record
    /// (they open a branch that is gone), and, up from each erased record, the system records a turn wrote for itself
    /// (the sections or tools that changed before its reply) that keep no live entry below. A retry writes one when the
    /// sections changed, under the message beside the other replies: left behind, it would be the newest branch there and
    /// the turn would open on it, showing no reply and no switcher (commit 7 retest, A1). A system record with anything
    /// live below it stays, as do the records above it.
    public func recordsLeftBehind(erasing ids: Set<String>) -> Set<String> {
        var gone = ids
        func dropSelects(under id: String) {
            for child in tree.children(of: id) where Self.isSelect(child) && !child.isErased { gone.insert(child.id) }
        }
        for id in ids { dropSelects(under: id) }
        /// Whether something live hangs below `id` once `gone` is erased (a side entry or a select shows nothing; what hangs
        /// below an erased record still counts).
        func keepsSomething(_ id: String, seen: inout Set<String>) -> Bool {
            for child in tree.children(of: id) where seen.insert(child.id).inserted {
                let shows = !gone.contains(child.id) && !ConversationTree.isSideEntry(child) && !Self.isSelect(child) && ConversationTree.isInContext(child)
                if shows || keepsSomething(child.id, seen: &seen) { return true }
            }
            return false
        }
        var frontier = Array(ids)
        while let id = frontier.popLast() {
            guard let parentId = tree.entry(id: id)?.parentId, !gone.contains(parentId), let parent = tree.entry(id: parentId), !parent.isErased,
                  case .message(.system(_)) = parent.body
            else { continue }
            var seen: Set<String> = []
            guard !keepsSomething(parentId, seen: &seen) else { continue }
            gone.insert(parentId)
            dropSelects(under: parentId)
            frontier.append(parentId)
        }
        return gone.subtracting(ids)
    }

    /// "Delete this and after" (Ato 5291): erases the record and every entry below it on every branch, tool calls
    /// included, so no branch is left hanging under an erased record. The conversation's own side entries below it
    /// (title `session_info`, `flowdown.meta`) are kept: they describe the conversation, not the branch, and never make
    /// a branch. Afterwards the active branch ends at the record's parent: a select record under the parent when
    /// another branch would open otherwise. When the parent keeps other replies (the record was one of several
    /// branches there), the active branch goes on through the parent to the leaf its remaining branches open at
    /// (`leafId(below:)`), since a select under the parent itself would make a branch beside them.
    public func eraseSubtree(from recordId: String) throws {
        guard let record = tree.entry(id: recordId) else { throw StoreError.unknownEntry(recordId) }
        let ids = Set(subtree(of: recordId).filter { $0.id == recordId || !Self.describesConversation($0) }.map(\.id))
        try eraseInFile(ids, dropToolCalls: ids)
        if let parent = record.parentId, tree.entry(id: parent) != nil {
            let leaf = tree.leafId(below: parent) ?? parent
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
        /// What arrived so far, as its interrupted record holds it.
        public var reply: PIAssistantMessage
        /// The process that wrote it (`FDConvStore.launchId`): a draft of the running process belongs to a reply that is
        /// still streaming, and is never recovered.
        public var launchId: String

        public init(parentId: String?, id: String, interruptedId: String?, reply: PIAssistantMessage, launchId: String = FDConvStore.launchId) {
            self.parentId = parentId
            self.id = id
            self.interruptedId = interruptedId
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
    /// place of the one written as the app went to the background when there is one, then removed. Nothing is written
    /// when the reply's record is in the file already, when nothing had arrived, or when the record it goes under is gone;
    /// the draft is removed then too. A draft that cannot be read is removed; one that cannot be written stays for the
    /// next open. Returns the record written.
    @discardableResult
    public func recoverReplyDraft() throws -> ConversationEntry? {
        guard !isClosed, FileManager.default.fileExists(atPath: replyDraftURL.path) else { return nil }
        guard let draft = readReplyDraft() else {
            removeReplyDraft()
            return nil
        }
        guard draft.launchId != Self.launchId else { return nil }
        func live(_ id: String?) -> ConversationEntry? { id.flatMap { tree.entry(id: $0) }.flatMap { $0.isErased ? nil : $0 } }
        let received = draft.reply.content.contains {
            switch $0 {
            case let .text(text): !text.text.isEmpty
            case let .thinking(thinking): !thinking.thinking.isEmpty
            default: false
            }
        }
        var written: ConversationEntry?
        if tree.entry(id: draft.id) == nil, received {
            if let interrupted = live(draft.interruptedId), case let .message(.assistant(message)) = interrupted.body,
               message.stopReason == Self.interruptedStopReason
            {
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
