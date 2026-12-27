import Foundation
import os

/// Removes the attachment files of deleted messages. An erased record keeps the names its message had
/// (`ConversationErasure.attachmentsKey`) beside the time it was erased (`fd.rev`), so every device knows them and counts
/// the same days. A file goes once nothing else in the conversation names it: at once in local storage, `waitInICloud`
/// after the last of its messages was deleted in iCloud, where another device may still use it.
///
/// A file that is gone cannot be brought back, one too many only takes room: whatever is not certain keeps every file, and
/// is looked at again later.
public enum AttachmentCleanup {
    public static let waitInICloud: TimeInterval = 7 * 24 * 60 * 60

    // MARK: Names

    /// What the erased records of a conversation say of a file.
    struct Erased: Equatable {
        /// When the last message with it was deleted; `Int64.max` when one of them does not say.
        var erasedAt: Int64
        /// The time of the last record that named it.
        var recordedAt: Int64
    }

    /// Whether `name` is made from the file's content (`ConversationAttachmentFile.fileName`).
    static func isContentName(_ name: String) -> Bool {
        let bytes = Array(name.utf8)
        guard (66 ... 80).contains(bytes.count), bytes[64] == UInt8(ascii: ".") else { return false }
        return bytes[..<64].allSatisfy(isHexDigit) && bytes[65...].allSatisfy { isHexDigit($0) || (0x61 ... 0x7A).contains($0 | 0x20) }
    }

    private static func isHexDigit(_ byte: UInt8) -> Bool { (0x30 ... 0x39).contains(byte) || (0x61 ... 0x66).contains(byte | 0x20) }

    /// The files a record names.
    static func names(in json: ConversationJSON) -> Set<String> {
        switch json {
        case let .string(text): isContentName(text) ? [text] : []
        case let .array(values): values.reduce(into: []) { $0.formUnion(names(in: $1)) }
        case let .object(fields): fields.values.reduce(into: []) { $0.formUnion(names(in: $1)) }
        default: []
        }
    }

    static func erased(in contents: ConversationFileContents) -> [String: Erased] {
        var lines: [String: ConversationLine] = [:]
        for line in contents.lines where line.isErased { if let id = line.id { lines[id] = line } }
        /// A version erased with its reply has no time of its own.
        func time(of line: ConversationLine) -> Int64 {
            var line = line
            var seen: Set<String> = []
            while let target = line.erasedBy {
                guard seen.insert(target).inserted, let next = lines[target] else { return .max }
                line = next
            }
            return line.rev ?? .max
        }
        var result: [String: Erased] = [:]
        for line in lines.values {
            guard let listed = line.entryFD[ConversationErasure.attachmentsKey] else { continue }
            let erasedAt = time(of: line), recordedAt = line.timestampMilliseconds ?? .min
            for name in names(in: listed) {
                let known = result[name] ?? Erased(erasedAt: .min, recordedAt: .min)
                result[name] = Erased(erasedAt: max(known.erasedAt, erasedAt), recordedAt: max(known.recordedAt, recordedAt))
            }
        }
        return result
    }

    /// Those of `files` that anything in the conversation names, apart from what its erased records had. Their content's hash
    /// counts, wherever it is.
    static func used(_ files: Set<String>, in contents: ConversationFileContents) -> Set<String> {
        var search = Search(files)
        for line in [contents.header].compactMap(\.self) + contents.lines {
            guard line.isErased, case var .object(fields) = line.json, case var .object(fd)? = fields["fd"] else {
                search.look(in: line.json)
                continue
            }
            fd[ConversationErasure.attachmentsKey] = nil
            fields["fd"] = .object(fd)
            search.look(in: .object(fields))
        }
        return search.found
    }

    private struct Search {
        private var wanted: [[UInt8]: Set<String>] = [:]
        private(set) var found: Set<String> = []

        init(_ files: Set<String>) {
            for file in files { wanted[file.utf8.prefix(64).map { $0 | 0x20 }, default: []].insert(file) }
        }

        mutating func look(in json: ConversationJSON) {
            switch json {
            case let .string(text): look(in: text)
            case let .array(values): for value in values { look(in: value) }
            case let .object(fields):
                for (key, value) in fields {
                    look(in: key)
                    look(in: value)
                }
            default: break
            }
        }

        private mutating func look(in text: String) {
            guard !wanted.isEmpty, text.utf8.count >= 64 else { return }
            let bytes = Array(text.utf8)
            var run = 0
            for (index, byte) in bytes.enumerated() {
                run = AttachmentCleanup.isHexDigit(byte) ? run + 1 : 0
                guard run >= 64, let files = wanted.removeValue(forKey: bytes[(index - 63) ... index].map { $0 | 0x20 }) else { continue }
                found.formUnion(files)
            }
        }
    }

    /// Those of `files` a copy of the conversation does without. None when it cannot be told: `contents` is not whole.
    static func unused(_ files: some Sequence<String>, in contents: ConversationFileContents) -> Set<String> {
        guard contents.header != nil, contents.skippedLineNumbers.isEmpty else { return [] }
        let named = Set(files.filter(isContentName))
        return named.isEmpty ? [] : named.subtracting(used(named, in: contents))
    }

    /// `unused` once all of `jsonls` are merged.
    static func unused(_ files: some Sequence<String>, merging jsonls: [Data]) -> Set<String> {
        guard let merged = try? ConversationMerge.merge(jsonls), merged.droppedLineCount == 0 else { return [] }
        return unused(files, in: merged.contents)
    }

    /// The files whose time is over in `package`: a copy of the conversation that still has them must not bring them back.
    static func expired(in contents: ConversationFileContents, of package: URL, now: Date = Date()) -> Set<String> {
        guard contents.header != nil, contents.skippedLineNumbers.isEmpty else { return [] }
        let wait = DataAreaRegistry.area(containing: package)?.kind == .local ? 0 : waitInICloud
        let latest = ConversationTimestamp.milliseconds(of: now.addingTimeInterval(-wait))
        let files = Set(erased(in: contents).filter { $0.value.erasedAt <= latest }.keys)
        return files.isEmpty ? [] : files.subtracting(used(files, in: contents))
    }

    /// `expired` once all of `files` are merged; none when one of them has a line that cannot be read.
    static func expired(merging files: [Data], in package: URL) -> Set<String> {
        let key = Data("\"\(ConversationErasure.attachmentsKey)\"".utf8)
        guard files.contains(where: { $0.range(of: key) != nil }), let merged = try? ConversationMerge.merge(files), merged.droppedLineCount == 0 else { return [] }
        return expired(in: merged.contents, of: package)
    }

    // MARK: Files Stored Before Their Record

    private static let stored = OSAllocatedUnfairLock<[String: [String: Int64]]>(initialState: [:])

    /// A file is stored before the record that names it is written. It stays until such a record, from `time` or later, is
    /// erased.
    static func noteStored(_ files: some Sequence<String>, of conversationId: String, at time: Int64) {
        let id = conversationId.lowercased()
        stored.withLock { stored in
            var known = stored[id] ?? [:]
            for file in files { known[file] = max(known[file] ?? .min, time) }
            stored[id] = known
        }
    }

    // MARK: Where To Look

    /// A package with a file that is to go. Only says where to look: the conversation itself says what goes and when.
    struct Waiting: Codable, Hashable {
        /// Its path below `Conversations/`.
        var package: String
        var conversationId: String
        var due: Int64
    }

    /// `Local/attachment-cleanups.json`.
    public static let fileName = "attachment-cleanups.json"
    private static let listLock = NSLock()

    static func fileURL(root: URL) -> URL {
        FDConvStore.localStateFolder(forRoot: root).appendingPathComponent(fileName, isDirectory: false)
    }

    static func waiting(root: URL) -> [Waiting] { (try? listLock.withLock { try readList(fileURL(root: root)) }) ?? [] }

    private static func readList(_ file: URL) throws -> [Waiting] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        let data = try Data(contentsOf: file)
        do { return try JSONDecoder().decode([Waiting].self, from: data) } catch {
            // Each conversation is noted again when its file changes or the index is made again.
            Logger.database.errorFile("[KWWK] the list of attachment files to remove cannot be decoded, started again: \(error.logCode)")
            return []
        }
    }

    /// `change` gets the entry of the package, and gives what it becomes.
    private static func update(_ package: String, root: URL, _ change: (Waiting?) -> Waiting?) throws {
        try listLock.withLock {
            let file = fileURL(root: root)
            var list = try readList(file)
            let index = list.firstIndex { $0.package == package }
            let old = index.map { list[$0] }
            let new = change(old)
            if new == nil { firstLooks.withLock { $0[lookKey(package, root: root)] = nil } }
            guard new != old else { return }
            if let index { list.remove(at: index) }
            if let new { list.append(new) }
            guard !list.isEmpty else { return try FileManager.default.removeItem(at: file) }
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try LocalStateFiles.encoded(list).write(to: file, options: .atomic)
        }
    }

    /// The index read this file: remembers it while it has files that are to go, and looks at it when their time is over.
    static func note(_ contents: ConversationFileContents, of package: DataAreaPackageSnapshot, in area: any DataArea, now: Date = Date()) {
        let erased = erased(in: contents)
        guard !erased.isEmpty, let id = contents.header?.id?.lowercased() else { return }
        let there = Set(erased.keys.filter {
            DataAreaItems.status(of: ConversationPackage.attachmentURL(package: package.packageURL, fileName: $0)) != .missing
        })
        let files: Set<String> = there.isEmpty ? [] : there.subtracting(used(there, in: contents))
        let due = files.compactMap { erased[$0]?.erasedAt }.min().map { self.due(erasedAt: $0, in: area) }
        var entry: Waiting?
        do {
            try update(package.relativePath, root: area.conversationsURL) { _ in
                entry = due.map { Waiting(package: package.relativePath, conversationId: id, due: $0) }
                return entry
            }
        } catch {
            Logger.database.errorFile("[KWWK] cannot note the attachment files to remove from conversation \(id): \(error.logCode)")
        }
        if let entry { look(at: entry, in: area, now: now) }
    }

    private static func due(erasedAt: Int64, in area: any DataArea) -> Int64 {
        let wait = area.kind == .iCloud ? Int64(waitInICloud * 1000) : 0
        return erasedAt > .max - wait ? .max : erasedAt + wait
    }

    /// Looks at every package whose files are due, each on its conversation's queue. Reads the list, so not on the main thread.
    public static func lookAtDue(in area: any DataArea, now: Date = Date()) {
        for entry in waiting(root: area.conversationsURL) { look(at: entry, in: area, now: now) }
    }

    /// `lookAtDue` at launch, and when the app comes back from the background. In iCloud it comes once there is a network, of
    /// which nothing is known at launch, and once more when that look can be confirmed: some people never come back within
    /// `confirmation`. Does nothing while nothing waits.
    public static func lookAndConfirm(in area: any DataArea, now: @escaping @Sendable () -> Date = { Date() }) {
        let list = waiting(root: area.conversationsURL), ms = ConversationTimestamp.milliseconds(of: now())
        guard !list.isEmpty else { return }
        let due = list.filter { $0.due <= ms }.count
        guard area.kind == .iCloud, due > 0 else { return lookAndLog(in: area, now: now()) }
        /// Not in a data area the app has left.
        let current: @Sendable () -> (any DataArea)? = { [weak area] in
            guard let area, DataAreaRegistry.area(containing: area.rootURL) === area else { return nil }
            return area
        }
        network.whenOnline({
            guard let area = current() else { return }
            let connection = network.connection
            lookAndLog(in: area, now: now())
            // In the background it would only begin anew, and might confirm itself over a sleep.
            later(secondLook) { if let area = current(), network.connection == connection { lookAtDue(in: area, now: now()) } }
        }, offline: { log(waiting: list.count, looks: Array(repeating: .offline, count: due)) })
    }

    private static func lookAndLog(in area: any DataArea, now: Date) {
        let list = waiting(root: area.conversationsURL), ms = ConversationTimestamp.milliseconds(of: now)
        let due = list.filter { $0.due <= ms }
        guard !due.isEmpty else { return log(waiting: list.count, looks: []) }
        let looks = OSAllocatedUnfairLock<[Look]>(initialState: [])
        for entry in due {
            look(at: entry, in: area, now: now) { result in
                let all = looks.withLock { looks in
                    looks.append(result)
                    return looks
                }
                if all.count == due.count { log(waiting: list.count, looks: all) }
            }
        }
    }

    /// Why files stay cannot be seen otherwise. Only numbers: not which conversations.
    private static func log(waiting: Int, looks: [Look]) {
        let missed = looks.filter { $0 != .counted }
        let reason = missed.isEmpty ? "none" : Set(missed.map(\.rawValue)).sorted().joined(separator: ",")
        SyncLog.info("attachments waiting=\(waiting) due=\(looks.count) counted=\(looks.count - missed.count) reason=\(reason)")
    }

    /// What a look at a package was worth, and why it was not.
    private enum Look: String {
        case counted
        case offline
        case notUpToDate = "not-up-to-date"
        /// Something of the package cannot be read, or is not here.
        case notWhole = "not-whole"
        case readOnly = "read-only"
        /// Less than `confirmation` after the first one.
        case tooSoon = "too-soon"
        case failed
    }

    private static func look(at entry: Waiting, in area: any DataArea, now: Date, completion: @escaping @Sendable (Look) -> Void = { _ in }) {
        let ms = ConversationTimestamp.milliseconds(of: now)
        guard entry.due <= ms else { return completion(.tooSoon) }
        guard !area.access.isReadOnly else { return completion(.readOnly) }
        let first = firstLook(at: entry.package, root: area.conversationsURL)
        guard first.map({ !($0 ... $0 + confirmation.lowerBound).contains(ms) }) ?? true else { return completion(.tooSoon) }
        DataAreaQueue.conversation(entry.conversationId).enqueue {
            do { try completion(clean(entry.package, of: entry.conversationId, in: area, now: now)) } catch {
                Logger.database.errorFile("[KWWK] cannot remove attachment files of conversation \(entry.conversationId), they stay for now: \(error.logCode)")
                completion(.failed)
            }
        }
    }

    // MARK: Removing

    /// Between these two the second look must come. A device that was off for weeks has not heard of the others when it starts:
    /// it must have been in reach of iCloud for a while. Not much longer: an app that sleeps does not hear that the network
    /// was gone.
    private static let confirmation: ClosedRange<Int64> = 10 * 60 * 1000 ... 60 * 60 * 1000
    /// From a look to the one that confirms it.
    private static let secondLook: TimeInterval = 11 * 60

    /// When something of a package was due here with nothing left to fetch from iCloud, and in which connection. Only in
    /// memory: nobody knows what the others did while the app was closed.
    private static let firstLooks = OSAllocatedUnfairLock<[String: (at: Int64, connection: UUID)]>(initialState: [:])

    private static func lookKey(_ package: String, root: URL) -> String { root.appendingPathComponent(package).path }

    static func firstLook(at package: String, root: URL) -> Int64? {
        let connection = network.connection
        return firstLooks.withLock { $0[lookKey(package, root: root)] }.flatMap { $0.connection == connection ? $0.at : nil }
    }

    /// The app goes to the background, or comes back from it. It may sleep there, and is not told that the network was gone: no
    /// look from before confirms one from after.
    public static func appWasAway() { network.startNewConnection() }

    /// Whether iCloud has this package as it is here, and nothing newer that is known here. Tests replace it.
    public static var isUpToDate: @Sendable (URL) -> Bool {
        get { hooks.withLock { $0.isUpToDate } }
        set { hooks.withLock { $0.isUpToDate = newValue } }
    }

    /// Called with the path of a package some files were removed from.
    public static var didRemove: (@Sendable (String) -> Void)? {
        get { hooks.withLock { $0.didRemove } }
        set { hooks.withLock { $0.didRemove = newValue } }
    }

    /// Tests replace it.
    static var network: DownloadNetworkMonitor {
        get { hooks.withLock { $0.network } }
        set { hooks.withLock { $0.network = newValue } }
    }

    /// Runs something once, so many seconds from now. Tests replace it.
    static var later: @Sendable (TimeInterval, @escaping @Sendable () -> Void) -> Void {
        get { hooks.withLock { $0.later } }
        set { hooks.withLock { $0.later = newValue } }
    }

    private struct Hooks {
        var isUpToDate: @Sendable (URL) -> Bool = AttachmentCleanup.isSynced
        var network = DownloadNetworkMonitor.shared
        var later: @Sendable (TimeInterval, @escaping @Sendable () -> Void) -> Void = {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + $0, execute: $1)
        }
        var didRemove: (@Sendable (String) -> Void)?
    }

    private static let hooks = OSAllocatedUnfairLock(initialState: Hooks())

    /// Of the package and of its jsonl: which of them iCloud tells about is its own affair.
    @Sendable static func isSynced(_ package: URL) -> Bool {
        var isUploaded = false
        for url in [package, ConversationPackage.jsonlURL(package: package)] {
            var fresh = url
            fresh.removeAllCachedResourceValues()
            guard let values = try? fresh.resourceValues(forKeys: [
                .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey, .ubiquitousItemIsUploadedKey, .ubiquitousItemHasUnresolvedConflictsKey,
            ]) else { return false }
            guard values.isUbiquitousItem == true else { continue }
            guard values.ubiquitousItemDownloadingStatus ?? .current == .current, values.ubiquitousItemIsUploaded ?? true,
                  values.ubiquitousItemHasUnresolvedConflicts != true
            else { return false }
            isUploaded = isUploaded || values.ubiquitousItemIsUploaded == true
        }
        return isUploaded
    }

    /// Removes the files that are due. On the conversation's queue, so nothing the app writes to it comes in between.
    private static func clean(_ path: String, of conversationId: String, in area: any DataArea, now: Date) throws -> Look {
        let root = area.conversationsURL
        let package = root.appendingPathComponent(path, isDirectory: true)
        let ms = ConversationTimestamp.milliseconds(of: now)
        return try DataAreaItems.withoutMaterializing {
            guard !area.access.isReadOnly else { return .readOnly }
            switch FDConvStore.packageStatus(of: package) {
            case .downloaded: break
            case .notDownloaded: return .notWhole
            // The index notes it again where it finds it.
            case .missing:
                try update(path, root: root) { _ in nil }
                return .counted
            }
            try ConversationConflicts.resolve(package: package, versions: area.versions)
            let isICloud = area.kind == .iCloud
            // Read first: when the network goes away from here on, this look does not count for the connection after it.
            let connection = network.connection
            guard !isICloud || network.isOnline else { return .offline }
            guard !isICloud || isUpToDate(package) else { return .notUpToDate }
            guard let files = try DataAreaFiles.reading(package, { try Files(in: $0, of: conversationId, area: area) }) else { return .notWhole }
            guard files.dueAt.contains(where: { $0.value <= ms }) else {
                try update(path, root: root) { files.entry(from: $0) }
                return .counted
            }
            if isICloud {
                let since = firstLook(at: path, root: root).map { ms - $0 } ?? .max
                if !(0 ... confirmation.upperBound).contains(since) {
                    let look = (at: ms, connection: connection)
                    firstLooks.withLock { $0[lookKey(path, root: root)] = look }
                }
                guard confirmation.contains(since) else { return .counted }
            }

            var removed: [String] = []
            defer {
                if !removed.isEmpty {
                    SyncLog.info("\(conversationId) attachments removed=\(removed.count) reason=message-deleted")
                    didRemove?(path)
                }
            }
            let left = try DataAreaFiles.writing(package, options: .forMerging) { actual -> Files? in
                guard [actual, ConversationPackage.jsonlURL(package: actual)].allSatisfy({ area.versions.conflictVersions(of: $0).isEmpty }),
                      !isICloud || (firstLook(at: path, root: root) != nil && isUpToDate(actual)), var files = try Files(in: actual, of: conversationId, area: area)
                else { return nil }
                for name in files.dueAt.filter({ $0.value <= ms }).keys.sorted() {
                    try FileManager.default.removeItem(at: ConversationPackage.attachmentURL(package: actual, fileName: name))
                    files.dueAt[name] = nil
                    removed.append(name)
                }
                return files
            }
            guard let left else { return .notUpToDate }
            try update(path, root: root) { left.entry(from: $0) }
            return .counted
        }
    }

    /// The files of a package that only erased records name, and when each is to go.
    private struct Files {
        var dueAt: [String: Int64] = [:]
        /// A draft, or a record on its way, needs one of them. Neither changes the file when it comes to nothing, so nobody
        /// would say to look here again.
        var isHeldBack = false

        /// Nil when something here may name a file and cannot be read, or is not here.
        init?(in package: URL, of conversationId: String, area: any DataArea) throws {
            let jsonl = ConversationPackage.jsonlURL(package: package)
            let folder = package.appendingPathComponent(ConversationFileFormat.attachmentsDirectoryName, isDirectory: true)
            let allowed = [jsonl.lastPathComponent, folder.lastPathComponent, ConversationFileFormat.filesDirectoryName]
            // A damaged file kept beside the jsonl may be all that names a picture.
            guard try DataAreaItems.contents(of: package).allSatisfy({ allowed.contains($0.name) }),
                  try DataAreaItems.readStatus(of: jsonl) == .downloaded
            else { return nil }
            let contents = try ConversationFileContents.parse(Data(contentsOf: jsonl))
            guard contents.header?.id?.lowercased() == conversationId, contents.skippedLineNumbers.isEmpty else { return nil }
            let erased = AttachmentCleanup.erased(in: contents)
            guard !erased.isEmpty, FileManager.default.fileExists(atPath: folder.path) else { return }
            let there = try DataAreaItems.contents(of: folder)
            guard try there.allSatisfy({ try DataAreaItems.readStatus(of: $0.url) == .downloaded }) else { return nil }

            var files = Set(there.map(\.name)).intersection(erased.keys)
            files.subtract(AttachmentCleanup.used(files, in: contents))
            for draft in try FDConvStore.replyDraftURLs(conversationId: conversationId, root: area.conversationsURL) where !files.isEmpty {
                var search = Search(files)
                try search.look(in: ConversationJSON.parse(Data(contentsOf: draft)))
                files.subtract(search.found)
                isHeldBack = isHeldBack || !search.found.isEmpty
            }
            let stored = AttachmentCleanup.stored.withLock { $0[conversationId] ?? [:] }
            for name in files {
                guard let file = erased[name] else { continue }
                guard file.recordedAt >= stored[name] ?? .min else {
                    isHeldBack = true
                    continue
                }
                dueAt[name] = AttachmentCleanup.due(erasedAt: file.erasedAt, in: area)
            }
        }

        func entry(from old: Waiting?) -> Waiting? {
            guard var entry = old else { return nil }
            guard let due = dueAt.values.min() else { return isHeldBack ? entry : nil }
            entry.due = isHeldBack ? min(entry.due, due) : due
            return entry
        }
    }
}
