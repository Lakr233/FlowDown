import Foundation

/// What a conversation's file says about the conversation as a whole (mapping 二.1, step 3): its title (`session_info`
/// `name`), its icon, whether it is a favourite and whether it renames itself (`flowdown.meta`: `icon`, `iconEmoji`,
/// `isFavorite`, `autoRename`, `modelId`). On the 6.0 path these are records appended when they change (`FDConvStore.describe`),
/// not columns of a database row.
///
/// Each field is the value of the latest record that sets it: latest by the record's own time, then by its id, the key
/// `ConversationMerge` orders lines by (after-write-wins). Where a line is in the file does not count, so two devices
/// that each renamed the conversation offline read the same title once their files are merged, whichever merged first.
/// A meta record sets only the fields it holds; an erased record sets nothing. (`ConversationTree.title` and `.meta`
/// go by the order of the lines, as pi does; the app reads this.)
public struct ConversationInfo: Equatable, Hashable, Sendable {
    public enum Icon: Equatable, Hashable, Sendable {
        /// An emoji, kept as the character (`iconEmoji`), as the app writes an icon from step 3 on: no picture is drawn.
        case emoji(String)
        /// A picture in the package's `attachments/`, by file name (`icon`): what the converter writes for an icon row,
        /// and what the app writes for a picture that is no emoji (a template's avatar).
        case attachment(String)
        /// No icon: it was taken away (`iconEmoji` empty).
        case removed

        /// Whether this icon references a picture file inside the package's `attachments/`.
        public var isAttachment: Bool {
            if case .attachment = self { return true }
            return false
        }
    }

    /// The fields of `flowdown.meta` this reads and writes.
    public enum Key {
        public static let icon = "icon"
        public static let iconEmoji = "iconEmoji"
        public static let isFavorite = "isFavorite"
        public static let autoRename = "autoRename"
        public static let modelId = "modelId"
    }

    public var title: String?
    public var icon: Icon?
    public var isFavorite: Bool?
    public var autoRename: Bool?
    /// The model chosen for this conversation; `nil` follows the default model.
    public var modelId: String?

    public init(title: String? = nil, icon: Icon? = nil, isFavorite: Bool? = nil, autoRename: Bool? = nil, modelId: String? = nil) {
        self.title = title
        self.icon = icon
        self.isFavorite = isFavorite
        self.autoRename = autoRename
        self.modelId = modelId
    }

    /// Sets nothing.
    public var isEmpty: Bool { title == nil && icon == nil && isFavorite == nil && autoRename == nil && modelId == nil }

    /// What the file's lines say.
    public init(contents: ConversationFileContents) { self.init(lines: contents.lines) }

    public init(lines: [ConversationLine]) {
        self.init()
        var titleStamp: Stamp?
        var iconStamp: Stamp?
        var favoriteStamp: Stamp?
        var renameStamp: Stamp?
        var modelStamp: Stamp?
        for line in lines where !line.isErased {
            guard let id = line.id else { continue }
            func stamp(_ field: String) -> Stamp { Stamp(milliseconds: Self.time(of: field, in: line), id: id) }
            switch line.type {
            case ConversationFileFormat.EntryType.sessionInfo:
                guard let name = line.json["name"]?.stringValue, Self.isNewer(stamp("name"), than: titleStamp) else { continue }
                titleStamp = stamp("name")
                title = name
            case ConversationFileFormat.EntryType.custom:
                guard line.json["customType"]?.stringValue == ConversationFileFormat.CustomType.meta, let data = line.json["data"]?.objectValue else { continue }
                if let icon = Self.icon(in: data), Self.isNewer(stamp(Key.icon), than: iconStamp) {
                    iconStamp = stamp(Key.icon)
                    self.icon = icon
                }
                if let value = data[Key.isFavorite]?.boolValue, Self.isNewer(stamp(Key.isFavorite), than: favoriteStamp) {
                    favoriteStamp = stamp(Key.isFavorite)
                    isFavorite = value
                }
                if let value = data[Key.autoRename]?.boolValue, Self.isNewer(stamp(Key.autoRename), than: renameStamp) {
                    renameStamp = stamp(Key.autoRename)
                    autoRename = value
                }
                if let value = data[Key.modelId]?.stringValue, !value.isEmpty, Self.isNewer(stamp(Key.modelId), than: modelStamp) {
                    modelStamp = stamp(Key.modelId)
                    modelId = value
                }
            default:
                continue
            }
        }
    }

    /// The fields `other` sets, over these.
    public func applying(_ other: ConversationInfo) -> ConversationInfo {
        ConversationInfo(
            title: other.title ?? title, icon: other.icon ?? icon, isFavorite: other.isFavorite ?? isFavorite, autoRename: other.autoRename ?? autoRename,
            modelId: other.modelId ?? modelId,
        )
    }

    /// The fields of `other` that differ from these (what to write so the file says `other`).
    public func changes(to other: ConversationInfo) -> ConversationInfo {
        ConversationInfo(
            title: other.title == title ? nil : other.title, icon: other.icon == icon ? nil : other.icon,
            isFavorite: other.isFavorite == isFavorite ? nil : other.isFavorite, autoRename: other.autoRename == autoRename ? nil : other.autoRename,
            modelId: other.modelId == modelId ? nil : other.modelId,
        )
    }

    /// The records that write these fields under `parentId` (the active leaf: they are side entries, which never choose a
    /// branch): a `session_info` for the title, one `flowdown.meta` with the other fields set, and nothing else.
    public func records(parentId: String?) -> [FDConvStore.Record] {
        var records: [FDConvStore.Record] = []
        if let title { records.append(FDConvStore.Record(parentId: parentId, body: .sessionInfo(name: title))) }
        var data: [String: ConversationJSON] = [:]
        switch icon {
        case let .emoji(emoji): data[Key.iconEmoji] = .string(emoji)
        case let .attachment(name): data[Key.icon] = .string(name)
        case .removed: data[Key.iconEmoji] = .string("")
        case nil: break
        }
        if let isFavorite { data[Key.isFavorite] = .bool(isFavorite) }
        if let autoRename { data[Key.autoRename] = .bool(autoRename) }
        if let modelId { data[Key.modelId] = .string(modelId) }
        if !data.isEmpty {
            records.append(FDConvStore.Record(parentId: parentId, body: .custom(customType: ConversationFileFormat.CustomType.meta, data: .object(data))))
        }
        return records
    }

    /// The icon a meta record sets: its emoji when it has the key (empty: removed), else its picture (empty: removed).
    static func icon(in data: [String: ConversationJSON]) -> Icon? {
        if let emoji = data[Key.iconEmoji]?.stringValue { return emoji.isEmpty ? .removed : .emoji(emoji) }
        if let name = data[Key.icon]?.stringValue { return name.isEmpty ? .removed : .attachment(name) }
        return nil
    }

    // MARK: Converted From 5.x

    /// In the `fd` of a converted record: the times of its fields that are older than the record itself.
    static let sinceKey = "since"

    /// When the field with this name in `line` was changed.
    static func time(of field: String, in line: ConversationLine) -> Int64 {
        line.entryFD[sinceKey]?[field]?.int64Value ?? line.timestampMilliseconds ?? .min
    }

    /// The records the conversion of 5.x data makes of the title and of the other fields. Every device with that data makes the same.
    static func convertedIds(_ conversationId: String) -> [String] {
        [".title", ".meta"].map { conversationId.lowercased() + $0 }
    }

    /// `line`, whose fields that are the same in `other`, another version of the record, are as old as the older of the two.
    /// Only these two are compared: of three versions with a value that went there and back, the order they meet in decides how old it is,
    /// until the results are merged once more.
    static func line(_ line: ConversationLine, unchangedSince other: ConversationLine) -> ConversationLine {
        guard !line.isErased, !other.isErased, case var .object(json) = line.json, let own = line.timestampMilliseconds, let its = other.timestampMilliseconds
        else { return line }
        func fields(_ line: ConversationLine) -> [String: ConversationJSON] {
            line.json["data"]?.objectValue ?? line.json["name"].map { ["name": $0] } ?? [:]
        }
        let values = fields(line), otherValues = fields(other)
        let times = line.entryFD[sinceKey], otherTimes = other.entryFD[sinceKey]
        var since: [String: Int64] = [:]
        for (field, value) in values {
            let time = times?[field]?.int64Value ?? own
            since[field] = otherValues[field] == value ? min(time, otherTimes?[field]?.int64Value ?? its) : time
        }
        guard let latest = since.values.max() else { return line }
        since = since.filter { $0.value < latest }
        json["timestamp"] = .string(ConversationTimestamp.string(milliseconds: latest))
        var fd = line.entryFD
        fd[sinceKey] = since.isEmpty ? nil : .object(since.mapValues(ConversationJSON.int))
        json["fd"] = .object(fd)
        let result = ConversationJSON.object(json)
        return result == line.json ? line : ConversationLine(json: result)
    }

    /// Whether `merged` is `existing` but for earlier times of the converted records, which change nothing of what is shown.
    static func onlyDatesDiffer(_ merged: ConversationFileContents, from existing: ConversationFileContents) -> Bool {
        let ids = Set((existing.sessionId ?? merged.sessionId).map(convertedIds) ?? [])
        let before = Dictionary(existing.lines.compactMap { line in line.id.map { ($0, line) } }) { $1 }
        guard existing.skippedLineNumbers.isEmpty, existing.header?.raw == merged.header?.raw,
              before.count == existing.lines.count, merged.lines.count == existing.lines.count
        else { return false }
        func undated(_ line: ConversationLine) -> [String: ConversationJSON]? {
            var json = line.json.objectValue
            json?["timestamp"] = nil
            return json
        }
        return merged.lines.allSatisfy { line in
            guard let id = line.id, let old = before[id] else { return false }
            return line.raw == old.raw || ids.contains(id) && undated(line) == undated(old)
        } && ConversationInfo(contents: merged) == ConversationInfo(contents: existing)
    }

    struct Stamp: Comparable {
        let milliseconds: Int64
        let id: String

        static func < (lhs: Stamp, rhs: Stamp) -> Bool {
            lhs.milliseconds != rhs.milliseconds ? lhs.milliseconds < rhs.milliseconds : lhs.id.utf8.lexicographicallyPrecedes(rhs.id.utf8)
        }
    }

    static func isNewer(_ stamp: Stamp, than known: Stamp?) -> Bool {
        guard let known else { return true }
        return known < stamp
    }
}

public extension FDConvStore {
    /// What the file says about the conversation (`ConversationInfo`).
    var info: ConversationInfo { ConversationInfo(contents: contents) }

    /// Writes what changed about the conversation (`change`: the fields to set, nothing else) as records under the active
    /// leaf: a title record, and one `flowdown.meta` record with the other fields set (mapping 二.1). The caller does not
    /// wait for the file (`appendWithoutWaiting`): the main thread changes a title and goes on (Ato 5711). An icon that is
    /// a picture (`.attachment`) comes with its bytes, `iconPicture`, which go into the package's `attachments/` first,
    /// under the name the record holds (`ConversationAttachmentFile.fileName`). Returns the records written.
    @discardableResult
    func describe(_ change: ConversationInfo, iconPicture: Data? = nil) throws -> [ConversationEntry] {
        try writeInfo(change.records(parentId: activeLeafId), icon: change.icon, iconPicture: iconPicture)
    }

    /// `describe` for what the app made up itself. The records are only a moment newer than what they replace here: what was chosen
    /// on another device, and is not here yet, is newer than they are and stays, whichever version of the app reads the file.
    /// `replacedTitle` is the title the app replaces. When the file has another one that was chosen, nothing is written.
    @discardableResult
    func describe(automatic change: ConversationInfo, replacing replacedTitle: String? = nil, iconPicture: Data? = nil) throws -> [ConversationEntry] {
        // The list may not know yet that a title was chosen. A converted conversation has its default title in the file.
        let known = ConversationInfo(contents: contents)
        guard known.title == nil || known.autoRename != false || known.title == replacedTitle else { return [] }
        return try describe(change, iconPicture: iconPicture) { replaced in
            (replaced ?? contents.header?.timestampMilliseconds ?? ConversationTimestamp.milliseconds(of: Date())) + 1
        }
    }

    /// `describe` for what was changed at `changedAt` and may have waited since: what another device changed later stays. What
    /// was there before is replaced, also when it comes from a clock that is ahead.
    @discardableResult
    func describe(_ change: ConversationInfo, changedAt: Int64, iconPicture: Data? = nil) throws -> [ConversationEntry] {
        let now = ConversationTimestamp.milliseconds(of: Date())
        return try describe(change, iconPicture: iconPicture) { replaced in
            guard let replaced else { return changedAt }
            // Several changes made here in the same moment follow each other, a millisecond apart.
            let isNewer = replaced > changedAt + 100 && replaced <= now
            return isNewer ? changedAt : max(changedAt, replaced + 1)
        }
    }

    /// `time` gets the time of the last record that sets what is changed, and returns the one of the new record.
    private func describe(_ change: ConversationInfo, iconPicture: Data?, time: (_ replaced: Int64?) -> Int64) throws -> [ConversationEntry] {
        var others = change
        others.title = nil
        let changes = [ConversationInfo(title: change.title), others].filter { !$0.isEmpty }.map { info in
            let fields = PendingConversationEdit.Field.allCases.filter(info.has)
            let replaced = contents.lines.filter { line in fields.contains(where: ConversationInfo(lines: [line]).has) }.compactMap(\.timestampMilliseconds).max()
            return (info: info, milliseconds: time(replaced))
        }
        return try describe(changes, iconPicture: iconPicture)
    }

    /// `describe` for a conversation no store is open for (the conversation list changes one that is not shown): on its
    /// queue, without waiting (`DataAreaQueue.enqueue`), its package opened there (made when it has none:
    /// converted from `storage`'s rows when it has some, else empty) and the records appended to it. When the package
    /// is in iCloud and not downloaded yet (step 3, commit 4; Ato 5738 item 1), the change is recorded in `Local/`
    /// (`PendingConversationEdits`, never inside the data area), its download is requested, and the records are written
    /// once it arrives and removed locally only after that write succeeds. `completion` runs on the queue once the file
    /// is written (or the edit is recorded locally for a not-downloaded package), with the error when it could not be.
    /// `root` is resolved there: while the app's data area is being opened (step 3, commit 3.5) the queue waits for it,
    /// not the caller. `changedAt` is when the change was made, however long it waits. `isAutomatic`, `replacedTitle`: as in
    /// `describe(automatic:)`; nothing is kept for a package that is not here.
    static func describe(
        _ change: ConversationInfo, iconPicture: Data? = nil, conversationId: String, creation: Date,
        packagePath: String? = nil, root: @autoclosure @escaping @Sendable () throws -> URL,
        storage: (any LegacyDatabaseReading)? = nil, localModels: [String: String] = [:], createIfMissing: Bool = true,
        changedAt: Int64 = ConversationTimestamp.milliseconds(of: Date()), isAutomatic: Bool = false, replacedTitle: String? = nil,
        completion: (@Sendable (Error?) -> Void)? = nil,
    ) {
        guard !change.isEmpty else {
            completion?(nil)
            return
        }
        let id = conversationId.lowercased()
        let rows = UncheckedStorage(storage)
        let creationMs = ConversationTimestamp.milliseconds(of: creation)
        DataAreaQueue.conversation(id).enqueue {
            do {
                let resolvedRoot = try root()
                let resolvedPath = packagePath
                    ?? ConversationIndex.packagePath(fromPlaceholderId: id)
                    ?? ConversationPackage.relativePath(conversationId: id, creationMilliseconds: creationMs)
                let package = resolvedRoot.appendingPathComponent(resolvedPath, isDirectory: true)
                if id.hasPrefix(ConversationIndex.placeholderIdPrefix) {
                    let status = packageStatus(of: package)
                    // With a deletion marker it stays a pending edit, which looks at the marker: a line newer than the
                    // deletion would bring the conversation back on every device.
                    if status == .downloaded,
                       let realId = Self.conversationId(ofPackage: package),
                       ConversationDeletion.isValidMarkerConversationId(realId),
                       DataAreaItems.status(of: ConversationDeletion.markerURL(root: resolvedRoot, conversationId: realId)) == .missing
                    {
                        // Never open or write a real package on the placeholder queue (Ato 5768 H3): forward onto the
                        // real conversation's serial queue once its header UUID is known.
                        describe(
                            change, iconPicture: iconPicture, conversationId: realId, creation: creation,
                            packagePath: resolvedPath, root: resolvedRoot, storage: rows.storage,
                            localModels: localModels, createIfMissing: false, changedAt: changedAt, isAutomatic: isAutomatic,
                            replacedTitle: replacedTitle, completion: completion,
                        )
                        return
                    }
                    guard !isAutomatic else {
                        completion?(nil)
                        return
                    }
                    let edit = PendingConversationEdit(
                        conversationId: nil,
                        packagePath: resolvedPath,
                        creationMs: creationMs,
                        info: change,
                        iconPicture: iconPicture,
                        updatedAtMs: changedAt,
                    )
                    try PendingConversationEdits.record(edit, in: PendingConversationEdits.fileURL(root: resolvedRoot))
                    if status == .notDownloaded {
                        try? DataAreaRegistry.area(containing: package)?.startDownloading(package)
                    }
                    Logger.database.infoFile("[KWWK] recorded pending info edit in Local/ for placeholder conversation \(SyncLog.package(resolvedPath))")
                    completion?(nil)
                    return
                }
                let store = try openOnQueue(
                    id: id, conversationId: conversationId, creation: creation, root: resolvedRoot, packageOverride: package,
                    storage: rows.storage, localModels: localModels, createIfMissing: createIfMissing, now: { Date() },
                )
                if isAutomatic {
                    try store.describe(automatic: change, replacing: replacedTitle, iconPicture: iconPicture)
                } else {
                    try store.describe(change, changedAt: changedAt, iconPicture: iconPicture)
                }
                try store.synchronize()
                completion?(nil)
            } catch let areaError as DataAreaError where { if case .notDownloaded = areaError { true } else { false } }() {
                guard !isAutomatic else {
                    completion?(nil)
                    return
                }
                do {
                    let resolvedRoot = try root()
                    let resolvedPath = packagePath ?? ConversationPackage.relativePath(conversationId: id, creationMilliseconds: creationMs)
                    let package = locatePackage(conversationId: id, creation: creation, indexedPath: resolvedPath, root: resolvedRoot)
                    let edit = PendingConversationEdit(
                        conversationId: id.hasPrefix(ConversationIndex.placeholderIdPrefix) ? nil : id,
                        packagePath: relativePath(ofPackage: package, root: resolvedRoot) ?? resolvedPath,
                        creationMs: creationMs,
                        info: change,
                        iconPicture: iconPicture,
                        updatedAtMs: changedAt,
                    )
                    try PendingConversationEdits.record(edit, in: PendingConversationEdits.fileURL(root: resolvedRoot))
                    try? DataAreaRegistry.area(containing: package)?.startDownloading(package)
                    Logger.database.infoFile("[KWWK] recorded pending info edit in Local/ for not-downloaded conversation \(SyncLog.id(id))")
                    completion?(nil)
                } catch {
                    Logger.database.errorFile("[KWWK] cannot record pending info edit for not-downloaded conversation \(SyncLog.id(id)): \(error.logCode)")
                    completion?(error)
                }
            } catch {
                Logger.database.errorFile("[KWWK] cannot write the info of conversation \(SyncLog.id(id)) to its file: \(error.logCode)")
                completion?(error)
            }
        }
    }

    /// A picture into a package's `attachments/` under `name`, unless a file of that name is there (names are content
    /// hashes), in a coordinated write: a temporary file renamed into place. Never makes the package.
    static func storePicture(_ data: Data, named name: String, in package: URL) throws {
        guard !name.isEmpty, !name.contains("/") else { return }
        try writeAttachment(data, named: name, in: package)
    }
}

extension FDConvStore {
    /// `describe` for what was changed at another time than now. The records have that time: what another device changed or
    /// deleted later wins, also when it arrives after them. One that is older than its parent does not disturb the order
    /// (`ConversationMerge.ordered`).
    @discardableResult
    func describe(_ changes: [(info: ConversationInfo, milliseconds: Int64)], iconPicture: Data?) throws -> [ConversationEntry] {
        let records: [Record] = changes.flatMap { change in
            change.info.records(parentId: activeLeafId).map { record in
                var record = record
                record.milliseconds = change.milliseconds
                return record
            }
        }
        return try writeInfo(records, icon: changes.last { $0.info.icon != nil }?.info.icon, iconPicture: iconPicture)
    }

    private func writeInfo(_ records: [Record], icon: ConversationInfo.Icon?, iconPicture: Data?) throws -> [ConversationEntry] {
        guard !records.isEmpty else { return [] }
        var prepare: (@Sendable (URL) throws -> Void)?
        if case let .attachment(name) = icon, let iconPicture, !iconPicture.isEmpty {
            prepare = { package in try Self.storePicture(iconPicture, named: name, in: package) }
        }
        return try appendWithoutWaiting(records, prepare: prepare)
    }
}

/// The legacy database reader handed to the conversation's queue with the work that converts its rows (read only there).
private final class UncheckedStorage: @unchecked Sendable {
    let storage: (any LegacyDatabaseReading)?
    init(_ storage: (any LegacyDatabaseReading)?) { self.storage = storage }
}
