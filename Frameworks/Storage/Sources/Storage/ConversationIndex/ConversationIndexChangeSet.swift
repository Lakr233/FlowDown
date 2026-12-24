import Foundation

/// What one reconciliation changed in the conversation index: the only rows the list and the sidebar need to touch.
public struct ConversationIndexChangeSet: Equatable, Sendable {
    /// Rows written, as they are now.
    public var upserted: [ConversationIndexEntry] = []
    /// Which of `upserted` were not in the index before.
    public var addedIds: Set<String> = []
    /// Rows no longer in the index.
    public var removedIds: Set<String> = []
    /// Package paths that could not be read, and those that can be read again (or are gone).
    public var unreadableAdded: Set<String> = []
    public var unreadableCleared: Set<String> = []
    /// Row id → the row that stands for the same package now (a placeholder that arrived, a damaged package fixed).
    public var replacedPlaceholders: [String: String] = [:]
    /// Deletion markers that appeared and disappeared in `Deleted/`.
    public var deletedMarkersAdded: Set<String> = []
    public var deletedMarkersRemoved: Set<String> = []
    /// Only this app's own write to one package led to this.
    public var isOwnWrite = false

    public init() {}

    public var isEmpty: Bool {
        upserted.isEmpty && removedIds.isEmpty && unreadableAdded.isEmpty && unreadableCleared.isEmpty
            && replacedPlaceholders.isEmpty && deletedMarkersAdded.isEmpty && deletedMarkersRemoved.isEmpty
    }

    /// `+added ~changed -removed !unreadable`, for the log.
    public var summary: String {
        "+\(addedIds.count) ~\(upserted.count - addedIds.count) -\(removedIds.count) !\(unreadableAdded.count)"
    }

    /// `summary`, and which rows they are. The size and the last message's time are the same on every device that has the same
    /// file.
    public var logText: String {
        var text = "\(summary) own=\(isOwnWrite ? "yes" : "no")"
        guard upserted.count + removedIds.count <= SyncLog.namedLimit else { return text }
        for entry in upserted {
            let state = entry.isDownloaded ? "bytes=\(entry.jsonlSize) last=\(SyncLog.time(entry.latestChatMessageMs))" : "not downloaded"
            text += " \(SyncLog.name(entry.id))(\(state))"
        }
        for id in removedIds.sorted() { text += " \(SyncLog.name(id))(removed)" }
        return text
    }
}

/// The index as one pass sees and changes it: reads fall through to `index.sqlite` (or come from a preloaded copy for a
/// full pass), writes are held until `flush()`, and what changed since the last `takeChanges()` is kept by row.
final class ConversationIndexEditor {
    private let index: ConversationIndex
    private let isPreloaded: Bool
    private var byId: [String: ConversationIndexEntry?] = [:]
    private var idByPath: [String: String?] = [:]
    private var duplicateIds: [String: Set<String>] = [:]
    private var upserts: [String: ConversationIndex.UpsertItem] = [:]
    private var removals: Set<String> = []
    /// Rows touched since the last `takeChanges()`, with whether they were in the index then.
    private var touched: [String: Bool] = [:]

    init(index: ConversationIndex, preload: Bool) throws {
        self.index = index
        isPreloaded = preload
        guard preload else { return }
        for entry in try index.allEntries() {
            byId[entry.id.lowercased()] = .some(entry)
            if entry.problem == .duplicate { duplicateIds[entry.originalId, default: []].insert(entry.id.lowercased()) }
            // A path has one row; a conversation wins over a placeholder left beside it.
            if case let known?? = idByPath[entry.packagePath], !known.hasPrefix(ConversationIndex.placeholderIdPrefix) { continue }
            idByPath[entry.packagePath] = .some(entry.id.lowercased())
        }
    }

    var allEntries: [ConversationIndexEntry] { byId.values.compactMap(\.self) }

    func entry(id: String) throws -> ConversationIndexEntry? {
        let key = id.lowercased()
        if let known = byId[key] { return known }
        guard !isPreloaded else { return nil }
        let found = try index.entry(id: key)
        byId[key] = .some(found)
        return found
    }

    func entry(path: String) throws -> ConversationIndexEntry? {
        if let known = idByPath[path] { return try known.flatMap { try entry(id: $0) } }
        guard !isPreloaded else { return nil }
        // The row the index has at this path may already have moved or gone in this pass.
        guard let found = try index.entry(packagePath: path), let current = try entry(id: found.id), current.packagePath == path else {
            idByPath[path] = .some(nil)
            return nil
        }
        idByPath[path] = .some(current.id.lowercased())
        return current
    }

    func duplicates(ofConversationId id: String) throws -> [ConversationIndexEntry] {
        let key = id.lowercased()
        if !isPreloaded, duplicateIds[key] == nil {
            duplicateIds[key] = try Set(index.duplicateEntries(ofConversationId: key).map(\.id))
        }
        return try (duplicateIds[key] ?? []).sorted().compactMap { try entry(id: $0) }.filter { $0.originalId == key }
    }

    func put(_ entry: ConversationIndexEntry, messages: [ConversationIndexMessageText]? = nil, replaceFTS: Bool) throws {
        let key = entry.id.lowercased()
        let previous = try self.entry(id: key)
        if let previous, previous.packagePath != entry.packagePath, case let owner?? = idByPath[previous.packagePath], owner == key {
            idByPath[previous.packagePath] = .some(nil)
        }
        if entry.problem == .duplicate {
            _ = try duplicates(ofConversationId: entry.originalId)
            duplicateIds[entry.originalId, default: []].insert(key)
        }
        if touched[key] == nil { touched[key] = previous != nil }
        byId[key] = .some(entry)
        idByPath[entry.packagePath] = .some(key)
        var item = ConversationIndex.UpsertItem(entry: entry, messages: messages, replaceFTS: replaceFTS)
        if !replaceFTS, let held = upserts[key], held.replaceFTS {
            item.messages = held.messages
            item.replaceFTS = true
        }
        upserts[key] = item
    }

    func remove(id: String) throws {
        let key = id.lowercased()
        let previous = try entry(id: key)
        if touched[key] == nil { touched[key] = previous != nil }
        if let previous {
            if case let owner?? = idByPath[previous.packagePath], owner == key { idByPath[previous.packagePath] = .some(nil) }
            if !isPreloaded, idByPath[previous.packagePath] == nil { idByPath[previous.packagePath] = .some(nil) }
            duplicateIds[previous.originalId]?.remove(key)
        }
        byId[key] = .some(nil)
        upserts[key] = nil
        removals.insert(key)
    }

    /// Writes what was changed so far in one transaction. Returns whether there was anything to write.
    @discardableResult
    func flush() throws -> Bool {
        guard !upserts.isEmpty || !removals.isEmpty else { return false }
        let items = upserts.values.sorted { $0.entry.id < $1.entry.id }
        try index.upsertBatch(items, removingIds: removals.sorted())
        upserts.removeAll()
        removals.removeAll()
        return true
    }

    /// The rows added, changed and removed since the last call.
    func takeChanges() -> ConversationIndexChangeSet {
        var changes = ConversationIndexChangeSet()
        for (id, existed) in touched {
            if let entry = byId[id] ?? nil {
                changes.upserted.append(entry)
                if !existed { changes.addedIds.insert(id) }
            } else {
                changes.removedIds.insert(id)
            }
        }
        changes.upserted.sort { $0.createdMs != $1.createdMs ? $0.createdMs > $1.createdMs : $0.id < $1.id }
        touched.removeAll()
        return changes
    }
}
