import Foundation

/// `Local/icloud-move.json`: which items in `LocalData/` still have to go into whose iCloud. Written before the first one is
/// moved and kept until the last one is there: once iCloud is open nothing else reads `LocalData/`, and an item left in it
/// (the app was closed halfway, or its iCloud copy is not downloaded yet) must not go into the iCloud of somebody else.
public struct ICloudMoveRecord: Codable, Equatable, Sendable {
    public static let currentVersion = 1

    public struct Account: Codable, Equatable, Sendable {
        /// The account's archived identity token.
        public var token: Data?
        /// Paths as in `DataAreaMergeReport`: a conversation's in `Conversations/`, or `Models/<file>`.
        public var items: Set<String>
        /// The deletion markers of both sides were merged. Not done again: an item can have been made anew since.
        public var hasMergedMarkers: Bool?
        /// Those of `items` that were copied from this iCloud (`beginCopy`): one that is no longer there was deleted or renamed
        /// there, and is not made again.
        public var copied: Set<String>?
    }

    public var version = currentVersion
    /// By the identity of the iCloud data area.
    public var accounts: [String: Account] = [:]

    public init() {}

    /// The identity is a hash of the token, whose bytes can change with the system for the same account.
    func key(of identity: String, token: Data?) -> String? {
        if accounts[identity] != nil { return identity }
        guard let token else { return nil }
        return accounts.first { $0.value.token != nil && DataAreaAccountIdentity.tokensEqual($0.value.token, token) }?.key
    }

    public func account(of identity: String, token: Data?) -> Account? {
        key(of: identity, token: token).flatMap { accounts[$0] }
    }

    /// The items that wait for any other account.
    public func itemsOfOthers(than identity: String, token: Data?) -> Set<String> {
        let own = key(of: identity, token: token)
        return accounts.filter { $0.key != own }.values.reduce(into: []) { $0.formUnion($1.items) }
    }
}

public enum ICloudMoveStore {
    public static let fileName = "icloud-move.json"
    private static let lock = NSLock()

    /// In `LocalDirectories.local`.
    public static func fileURL(in local: URL) -> URL {
        local.appendingPathComponent(fileName, isDirectory: false)
    }

    /// Nil without a file, and for one that cannot be decoded, which is moved aside: the items then stay in `LocalData/`,
    /// where turning sync off shows them. Throws when it is there and cannot be read now.
    public static func read(from url: URL) throws -> ICloudMoveRecord? {
        try lock.withLock { try readLocked(from: url) }
    }

    /// Everything in `local`, which is in use until now, goes to the account `identity`, except what waits for another one.
    /// Returns the record as it was before, for `restore`.
    @discardableResult
    public static func begin(from local: any DataArea, to identity: String, token: Data?, at url: URL) throws -> ICloudMoveRecord? {
        try lock.withLock {
            let before = try readLocked(from: url)
            var record = before ?? ICloudMoveRecord()
            let items = itemPaths(in: local).subtracting(record.itemsOfOthers(than: identity, token: token))
            if let key = record.key(of: identity, token: token) { record.accounts[key] = nil }
            if !items.isEmpty || !DataAreaItems.list(in: local.deletedURL).isEmpty {
                record.accounts[identity] = .init(token: token, items: items, hasMergedMarkers: nil)
            }
            try writeLocked(record, to: url)
            return before
        }
    }

    /// Before `icloud` is copied to this device, to be used there instead: when the app is closed halfway, what is copied by then
    /// goes back into this iCloud, and into no other one. The record is dropped once `local` is in use (`localIsInUse`).
    public static func beginCopy(of icloud: any DataArea, to local: any DataArea, token: Data?, at url: URL) throws {
        try lock.withLock {
            var record = try readLocked(from: url) ?? ICloudMoveRecord()
            let key = record.key(of: icloud.identity, token: token) ?? icloud.identity
            // The deletion markers of a copy are the ones of `icloud`.
            var account = record.accounts[key] ?? .init(token: token, items: [], hasMergedMarkers: true)
            let items = itemPaths(in: icloud)
            account.items.formUnion(items)
            guard !account.items.isEmpty else { return }
            // What waited on this device before the copy can hold more than iCloud does.
            account.copied = (account.copied ?? []).union(items.subtracting(itemPaths(in: local)))
            record.accounts[key] = account
            try writeLocked(record, to: url)
        }
    }

    /// Takes what is moved out of the record after a merge, and the account once nothing is left. What could not be erased stays
    /// in it: it is tried again before the next move, and goes on when it was written since. Returns its entry.
    @discardableResult
    public static func finish(
        _ report: DataAreaMergeReport, from local: any DataArea, to identity: String, token: Data?, at url: URL,
    ) throws -> ICloudMoveRecord.Account? {
        try lock.withLock {
            guard var record = try readLocked(from: url), let key = record.key(of: identity, token: token),
                  var account = record.accounts[key]
            else { return nil }
            account.items = itemPaths(in: local).subtracting(record.itemsOfOthers(than: identity, token: token))
            if !report.destinationReadOnly, !report.waitingForDownload.contains(where: { $0.hasPrefix("Deleted/") }) {
                account.hasMergedMarkers = true
            }
            let isDone = !report.destinationReadOnly && report.waitingForDownload.isEmpty && report.failedItems.isEmpty && account.items.isEmpty
            record.accounts[key] = isDone ? nil : account
            try writeLocked(record, to: url)
            return isDone ? nil : account
        }
    }

    /// Nothing waits for the account any more: this device's data is in use itself again, or was erased.
    public static func forget(_ identity: String, token: Data?, at url: URL) throws {
        try lock.withLock {
            guard var record = try readLocked(from: url), let key = record.key(of: identity, token: token) else { return }
            record.accounts[key] = nil
            try writeLocked(record, to: url)
        }
    }

    /// The data on this device was erased. What came there since goes on waiting for its account, and goes into no other iCloud.
    public static func forgetErased(in local: any DataArea, at url: URL) throws {
        try lock.withLock {
            guard var record = try readLocked(from: url) else { return }
            let paths = itemPaths(in: local)
            for (key, account) in record.accounts {
                let items = account.items.intersection(paths)
                record.accounts[key] = items.isEmpty ? nil : .init(
                    token: account.token, items: items, hasMergedMarkers: account.hasMergedMarkers, copied: account.copied?.intersection(paths),
                )
            }
            try writeLocked(record, to: url)
        }
    }

    /// Before the data on this device is opened, where every item can be changed: none counts as a mere copy any more, and none
    /// waits for `left`, the iCloud data area that sync was turned off for. Returns the record as it was before, for `restore`;
    /// nil when it stays as it is.
    static func localIsInUse(after left: DataAreaState?, at url: URL) throws -> ICloudMoveRecord? {
        try lock.withLock {
            guard let before = try readLocked(from: url) else { return nil }
            var record = before
            if let left, let key = record.key(of: left.identity, token: left.ubiquityIdentityToken) { record.accounts[key] = nil }
            for key in record.accounts.keys { record.accounts[key]?.copied = nil }
            guard record != before else { return nil }
            try writeLocked(record, to: url)
            return before
        }
    }

    /// What waits for the account in `local`, for `EraseRecord`: when the app is closed now, the next launch puts it into iCloud.
    public static func waiting(
        for identity: String, token: Data?, in local: any DataArea, at url: URL,
    ) throws -> (conversations: [EraseRecord.Conversation], smallFiles: [String]) {
        guard let account = try read(from: url)?.account(of: identity, token: token) else { return ([], []) }
        let paths = account.items.sorted()
        let conversations = paths.filter { kind(of: $0) == nil }.map { path in
            let id = FDConvStore.conversationId(ofPackage: self.url(of: path, in: local))
            return EraseRecord.Conversation(id: id.flatMap { ConversationDeletion.isValidMarkerConversationId($0) ? $0 : nil }, package: path)
        }
        return (conversations, paths.filter { kind(of: $0) != nil }.map { ($0 as NSString).lastPathComponent })
    }

    /// Erases what waits for the account with the rest of its data; it would be put into the erased iCloud later.
    public static func erase(_ identity: String, token: Data?, from local: any DataArea, at url: URL, didErase: () -> Void = {}) throws {
        guard let account = try read(from: url)?.account(of: identity, token: token) else { return }
        for path in account.items {
            try DataAreaFiles.remove(self.url(of: path, in: local))
            didErase()
        }
        try forget(identity, token: token, at: url)
    }

    /// The same when an erase goes on and something can be new since: only what is in `record`, and was not written again.
    /// Returns the paths that could not be erased, and which of the models, servers and templates in `record` are newer.
    public static func erase(
        listedIn record: EraseRecord, of identity: String, token: Data?, from local: any DataArea, at url: URL, didErase: () -> Void = {},
    ) throws -> (failed: [String: any Error], newerSmallFiles: Set<String>) {
        let waiting = try waiting(for: identity, token: token, in: local, at: url)
        var failed: [String: any Error] = [:], newer: Set<String> = []
        let byId = Dictionary(record.conversations.compactMap { listed in listed.id.map { ($0, listed) } }, uniquingKeysWith: { first, _ in first })
        let byPackage = Dictionary(record.conversations.compactMap { listed in listed.package.map { ($0, listed) } }, uniquingKeysWith: { first, _ in first })
        for conversation in waiting.conversations {
            guard let package = conversation.package,
                  let listed = conversation.id.flatMap({ byId[$0] }) ?? byPackage[package],
                  listed.id == nil || conversation.id == nil || listed.id == conversation.id
            else { continue }
            do {
                let result = try ConversationDeletion.erase(
                    .init(id: conversation.id ?? listed.id, package: package, fileDate: listed.fileDate),
                    erasedAt: record.erasedAt, root: local.conversationsURL, writesMarker: false,
                )
                if result == .erased { didErase() }
            } catch { failed[package] = error }
        }
        let names = Set((record.rest?.smallFiles ?? []).map { $0.lowercased() })
        for name in waiting.smallFiles where names.contains(name.lowercased()) {
            guard let file = SmallFileKind.parseMarkerName(name) else { continue }
            let item = file.kind.folderURL(in: local).appendingPathComponent(name, isDirectory: false)
            guard !EraseRecord.wasChanged(file.kind, at: item, after: record.erasedAt) else {
                newer.insert(name.lowercased())
                continue
            }
            do { try DataAreaFiles.remove(item) } catch { failed["\(file.kind.folderName)/\(name)"] = error }
        }
        return (failed, newer)
    }

    /// Nil removes the record.
    public static func restore(_ record: ICloudMoveRecord?, at url: URL) throws {
        try lock.withLock { try writeLocked(record ?? ICloudMoveRecord(), to: url) }
    }

    /// The ones of `paths` (`DataAreaMergeReport.waitingForDownload`) that are no longer waiting for a download in `icloud`.
    public static func downloaded(_ paths: [String], in icloud: any DataArea) -> Set<String> {
        Set(paths.filter { path in
            if path.hasPrefix("Deleted/") {
                let id = String(path.dropFirst("Deleted/".count))
                return ConversationDeletion.marker(at: ConversationDeletion.markerURL(root: icloud.conversationsURL, conversationId: id)) != .notDownloaded
            }
            let item = url(of: path, in: icloud)
            return (kind(of: path) == nil ? FDConvStore.packageStatus(of: item) : icloud.status(of: item)) != .notDownloaded
        })
    }

    // MARK: Internals

    private static func kind(of path: String) -> SmallFileKind? {
        SmallFileKind.allCases.first { path.hasPrefix("\($0.folderName)/") }
    }

    private static func url(of path: String, in area: any DataArea) -> URL {
        guard let smallFile = kind(of: path) else { return area.conversationsURL.appendingPathComponent(path, isDirectory: true) }
        return smallFile.folderURL(in: area).appendingPathComponent(String(path.dropFirst(smallFile.folderName.count + 1)), isDirectory: false)
    }

    private static func itemPaths(in area: any DataArea) -> Set<String> {
        var paths = Set(FDConvStore.packageItems(root: area.conversationsURL).compactMap {
            FDConvStore.relativePath(ofPackage: $0.url, root: area.conversationsURL)
        })
        for kind in SmallFileKind.allCases {
            for item in DataAreaItems.list(in: kind.folderURL(in: area)) where !item.isDirectory && kind.parseFileName(item.name) != nil {
                paths.insert("\(kind.folderName)/\(item.name)")
            }
        }
        return paths
    }

    private static func readLocked(from url: URL) throws -> ICloudMoveRecord? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let data = try Data(contentsOf: url)
        if let record = try? JSONDecoder().decode(ICloudMoveRecord.self, from: data) { return record }
        let aside = LocalStateFiles.asideURL(for: url)
        try FileManager.default.moveItem(at: url, to: aside)
        Logger.database.errorFile("[DataAreaSwitch] \(url.lastPathComponent) cannot be decoded, moved aside as \(aside.lastPathComponent)")
        return nil
    }

    private static func writeLocked(_ record: ICloudMoveRecord, to url: URL) throws {
        guard !record.accounts.isEmpty else {
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
            return
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try LocalStateFiles.encoded(record).write(to: url, options: .atomic)
    }
}
