import Foundation
import os

/// What "Erase All Data" has to erase in one data area, chosen when the person asks for it: what is made or added later is not
/// in it. Kept from before the first file goes until after the last one: when the app is closed halfway, the next launch goes
/// on with this, and erases nothing else.
public struct EraseRecord: Codable, Equatable, Sendable {
    public struct Conversation: Codable, Hashable, Sendable {
        /// Lowercased. Nil when its package does not say it.
        public var id: String?
        /// Its package's path in `Conversations/`. Nil when this device has none.
        public var package: String?
        /// The date of its file, when that was later than `erasedAt` (the clock was changed): not something written since.
        public var fileDate: Int64?

        /// Its id for the app, lowercased: a temporary one when only its package is known.
        public var listId: String { id ?? ConversationIndex.placeholderId(forPackagePath: package ?? "").lowercased() }

        public init(id: String?, package: String?, fileDate: Int64? = nil) {
            self.id = id
            self.package = package
            self.fileDate = fileDate
        }
    }

    /// What goes before the conversations.
    public struct Rest: Codable, Equatable, Sendable {
        /// The files of `Models/`, `MCP/`, `Templates/` and `ManagedModels/`, by name.
        public var smallFiles: [String]
        /// The names in the folder of the models installed on this device.
        public var localModels: [String]

        public init(smallFiles: [String], localModels: [String]) {
            self.smallFiles = smallFiles
            self.localModels = localModels
        }
    }

    /// What waits outside of the data area for the app to take it in, which it does by itself at a launch.
    public struct Incoming: Codable, Equatable, Sendable {
        /// Files in the inbox, by name, with the number the disk has for each: another one can come with the same name, and with
        /// any date.
        public var files: [String: UInt64]
        /// Changes made in Files, by the names of their folders.
        public var changes: [String]

        public init(files: [String: UInt64], changes: [String]) {
            self.files = files
            self.changes = changes
        }
    }

    public var areaIdentity: String
    /// The account's archived identity token: the identity is a hash of it, and its bytes can change with the system.
    public var accountToken: Data?
    public var erasedAt: Int64
    public var conversations: [Conversation]
    /// Nil once it is erased.
    public var rest: Rest?
    /// The folders of the databases 5.x set aside, by name. They go last: while anything else is left, they are all still there.
    public var setAsideDatabases: [String]?
    /// The 5.x database as it was at the tap, when it counts as erased, too. It goes after everything else, and stays when 5.x
    /// wrote to it since. Nil when it is another account's, and from versions that left it there.
    public var oldDatabase: OldDatabaseFingerprint?
    /// Kept from the tap on: nothing is erased yet, and nothing says so of the old data.
    public var isOnlyAskedFor: Bool?
    /// The files of `rest` once they are erased, while this device may still know which servers were on, their sign-ins and the
    /// default model.
    public var toForget: [String]?
    /// Who was signed in to iCloud then, also with sync off: the old iCloud history of that account counts as erased.
    /// Its archived identity token, or its CloudKit user without one.
    public var historyToken: Data?
    public var historyUser: String?
    /// It goes with the first part. Nothing is taken in before (`DataEraser.eraseIncomingOfClosedErase`).
    public var incoming: Incoming?

    public init(areaIdentity: String, accountToken: Data?, erasedAt: Int64, conversations: [Conversation], rest: Rest?) {
        self.areaIdentity = areaIdentity
        self.accountToken = accountToken
        self.erasedAt = erasedAt
        self.conversations = conversations
        self.rest = rest
    }

    /// Without those that are in it already.
    public mutating func add(_ more: [Conversation], smallFiles: [String]) {
        let known = Set(conversations.compactMap(\.id))
        conversations += more.filter { $0.id.map { !known.contains($0) } ?? true }
        let knownFiles = Set((rest?.smallFiles ?? []).map { $0.lowercased() })
        rest?.smallFiles += smallFiles.filter { !knownFiles.contains($0.lowercased()) }
    }

    /// Looks for the packages of those that had none, or have it elsewhere now: a migration that went on since may have written
    /// what was only in the old data.
    public mutating func findPackages(root: URL) {
        let missing = conversations.indices.filter { index in
            guard conversations[index].id != nil else { return false }
            return conversations[index].package.map { FDConvStore.packageStatus(of: root.appendingPathComponent($0, isDirectory: true)) == .missing } ?? true
        }
        guard !missing.isEmpty else { return }
        var paths: [String: String] = [:]
        for item in FDConvStore.packageItems(root: root) where item.status == .downloaded {
            guard let id = FDConvStore.conversationId(ofPackage: item.url) else { continue }
            paths[id] = FDConvStore.relativePath(ofPackage: item.url, root: root)
        }
        for index in missing {
            if let id = conversations[index].id, let path = paths[id] { conversations[index].package = path }
        }
    }

    /// By the ids for the app.
    public var deletionTimes: [String: Int64] {
        Dictionary(conversations.map { ($0.listId, erasedAt) }, uniquingKeysWith: { first, _ in first })
    }

    /// What of it has a file, as in `ICloudMoveRecord`.
    public var itemPaths: Set<String> {
        let files = (rest?.smallFiles ?? []).compactMap { name in SmallFileKind.parseMarkerName(name).map { "\($0.kind.folderName)/\(name)" } }
        return Set(conversations.compactMap(\.package) + files)
    }

    /// Whether a file or folder was made or written after `time`.
    public static func isNewer(_ url: URL, than time: Int64) -> Bool {
        let values = try? url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
        return [values?.creationDate, values?.contentModificationDate].contains { date in
            date.map { ConversationTimestamp.milliseconds(of: $0) > time } ?? false
        }
    }

    /// Whether a model, server, template or account says of itself that it was changed after `time`. A migration or a move into iCloud that
    /// went on since gives an old one a new file. True when it cannot be read.
    public static func wasChanged(_ kind: SmallFileKind, at url: URL, after time: Int64) -> Bool {
        guard isNewer(url, than: time) else { return false }
        guard let modified = (try? DataAreaFiles.read(url)).flatMap(kind.modifiedMs(of:)) else { return true }
        return modified > time
    }

    public func isOf(_ identity: String, token: Data?) -> Bool {
        areaIdentity == identity || accountToken != nil && DataAreaAccountIdentity.tokensEqual(accountToken, token)
    }

    /// Everything in `area` now. `listed` is what the app knows of its conversations, which saves reading their files: the
    /// ids, with the paths of their packages. `alsoSmallFiles` are names of files that only have to get a deletion marker.
    public static func everything(
        in area: any DataArea, token: Data?, erasedAt: Int64, listed: [(id: String, package: String?)],
        alsoSmallFiles: [String], localModels: [String],
    ) -> EraseRecord {
        let root = area.conversationsURL
        var idsByPath: [String: String] = [:]
        var others: Set<String> = []
        for (id, package) in listed {
            let id = id.lowercased()
            guard ConversationDeletion.isValidMarkerConversationId(id), ConversationIndex.packageProblem(ofRowId: id) == nil else { continue }
            if let package { idsByPath[package] = id } else { others.insert(id) }
        }
        var conversations: [Conversation] = []
        for item in FDConvStore.packageItems(root: root) {
            guard let path = FDConvStore.relativePath(ofPackage: item.url, root: root), !path.isEmpty else { continue }
            var id = idsByPath.removeValue(forKey: path)
            var fileDate: Int64?
            if item.status == .downloaded {
                if id == nil { id = FDConvStore.conversationId(ofPackage: item.url) }
                fileDate = LocalDirectoryPackageScanner.jsonlStat(of: ConversationPackage.jsonlURL(package: item.url)).mtimeMs
            }
            conversations.append(Conversation(
                id: id.flatMap { ConversationDeletion.isValidMarkerConversationId($0) ? $0 : nil }, package: path,
                fileDate: fileDate.flatMap { $0 > erasedAt ? $0 : nil },
            ))
        }
        // Without a package on this device: only in the old database, or only their row is known.
        others.formUnion(idsByPath.values)
        others.subtract(conversations.compactMap(\.id))
        conversations += others.sorted().map { Conversation(id: $0, package: nil) }

        var smallFiles: [String: String] = [:]
        let inFolders = SmallFileKind.allCases.flatMap { kind in
            DataAreaItems.list(in: kind.folderURL(in: area)).filter { !$0.isDirectory && kind.parseFileName($0.name) != nil }.map(\.name)
        }
        for name in alsoSmallFiles + inFolders where SmallFileKind.parseMarkerName(name) != nil { smallFiles[name.lowercased()] = name }
        return EraseRecord(
            areaIdentity: area.identity, accountToken: token, erasedAt: erasedAt, conversations: conversations,
            rest: Rest(smallFiles: smallFiles.values.sorted(), localModels: localModels),
        )
    }
}

/// `Local/erase.json`: the erases that are not finished, one per data area. The one of an iCloud account that is not in use
/// waits until it is. The one of the data on this device goes on also when iCloud is in use, before anything is moved there.
public enum EraseRecordStore {
    public static let fileName = "erase.json"
    private static let lock = NSLock()

    public static func fileURL(for area: any DataArea) -> URL {
        FDConvStore.localStateFolder(forRoot: area.conversationsURL).appendingPathComponent(fileName, isDirectory: false)
    }

    /// Nil without one, and for a file that cannot be decoded, which is moved aside: nothing is erased that is not known to
    /// have been asked for. Throws when it is there and cannot be read now.
    public static func record(for area: any DataArea, token: Data?) throws -> EraseRecord? {
        try lock.withLock { try readLocked(from: fileURL(for: area)).first { $0.isOf(area.identity, token: token) } }
    }

    /// Of every data area.
    public static func all(in folder: URL) throws -> [EraseRecord] {
        try lock.withLock { try readLocked(from: folder.appendingPathComponent(fileName, isDirectory: false)) }
    }

    public static func save(_ record: EraseRecord, for area: any DataArea) throws {
        try update(for: area, token: record.accountToken) { $0.append(record) }
    }

    public static func remove(for area: any DataArea, token: Data?) throws {
        try update(for: area, token: token) { _ in }
    }

    /// Whether the data on this device is in the file of `area`.
    public static func hasRecordOfThisDevice(beside area: any DataArea) throws -> Bool {
        try lock.withLock { try readLocked(from: fileURL(for: area)).contains { $0.areaIdentity == LocalDataArea.identity } }
    }

    private static func update(for area: any DataArea, token: Data?, _ change: (inout [EraseRecord]) -> Void) throws {
        try lock.withLock {
            let url = fileURL(for: area)
            var records = try readLocked(from: url)
            records.removeAll { $0.isOf(area.identity, token: token) }
            change(&records)
            try writeLocked(records, to: url)
        }
    }

    private static func readLocked(from url: URL) throws -> [EraseRecord] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let data = try Data(contentsOf: url)
        if let records = try? JSONDecoder().decode([EraseRecord].self, from: data) { return records }
        let aside = LocalStateFiles.asideURL(for: url)
        try FileManager.default.moveItem(at: url, to: aside)
        Logger.database.errorFile("[Erase] \(url.lastPathComponent) cannot be decoded, moved aside as \(aside.lastPathComponent)")
        return []
    }

    private static func writeLocked(_ records: [EraseRecord], to url: URL) throws {
        let manager = FileManager.default
        guard !records.isEmpty else {
            if manager.fileExists(atPath: url.path) { try manager.removeItem(at: url) }
            return
        }
        try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try LocalStateFiles.encoded(records).write(to: url, options: .atomic)
    }
}

/// The conversations being erased, by the folder they are in. For the app they are gone at once: the index leaves their
/// packages out, and with it the list, the search and the copy for Files, while the packages go one after the other.
public enum ConversationsBeingErased {
    private static let records = OSAllocatedUnfairLock<[String: EraseRecord]>(initialState: [:])

    /// Nil: none.
    public static func set(_ record: EraseRecord?, root: URL) {
        records.withLock { $0[root.standardizedFileURL.path] = record }
    }

    static func packages(root: URL) -> Set<String> {
        Set(record(root: root)?.conversations.compactMap(\.package) ?? [])
    }

    /// When each of them was erased, by its id for the app.
    public static func deletionTimes(root: URL) -> [String: Int64] {
        record(root: root)?.deletionTimes ?? [:]
    }

    private static func record(root: URL) -> EraseRecord? {
        records.withLock { $0[root.standardizedFileURL.path] }
    }
}
