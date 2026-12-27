import Darwin
import Foundation

/// The copy of the iCloud data area that the app keeps in the App Group for the Files extension, which cannot read iCloud
/// itself. It is disposable: whatever is missing or damaged here means "copy again", never "the person removed it".
///
/// `Conversations/`, `Models/`, and `ManagedModels/` have the shape of a data area. An item that is not downloaded is an
/// empty placeholder (`.<name>.icloud`), as iCloud's own.
public enum FilesCopy {
    public static let stateFileName = "copy.json"
    public static let catalogFileName = "catalog.json"
    static let stagingName = ".staging"

    /// `<container>/FlowDown/FilesCopy`.
    public static func rootURL(containerURL: URL) -> URL {
        containerURL
            .appendingPathComponent("FlowDown", isDirectory: true)
            .appendingPathComponent("FilesCopy", isDirectory: true)
    }

    public static func stateURL(root: URL) -> URL { root.appendingPathComponent(stateFileName, isDirectory: false) }
    public static func catalogURL(root: URL) -> URL { root.appendingPathComponent(catalogFileName, isDirectory: false) }
    public static func conversationsURL(root: URL) -> URL { root.appendingPathComponent(DataAreaLayout.conversations, isDirectory: true) }
    public static func modelsURL(root: URL) -> URL { root.appendingPathComponent(DataAreaLayout.models, isDirectory: true) }
    public static func managedModelsURL(root: URL) -> URL { root.appendingPathComponent(DataAreaLayout.managedModels, isDirectory: true) }
    static func wantedURL(root: URL) -> URL { root.appendingPathComponent("wanted.txt", isDirectory: false) }
    public static func stagingURL(root: URL) -> URL { root.appendingPathComponent(stagingName, isDirectory: true) }

    /// The person opened a conversation in Files that is not downloaded. Only the app can ask iCloud for it.
    public static func want(conversation path: String, root: URL) {
        let file = open(wantedURL(root: root).path, O_WRONLY | O_CREAT | O_APPEND, 0o644)
        guard file >= 0 else { return }
        defer { close(file) }
        let line = Data((path + "\n").utf8)
        _ = line.withUnsafeBytes { write(file, $0.baseAddress, $0.count) }
    }

    /// The conversations wanted since the last time, by path.
    public static func takeWanted(root: URL) -> Set<String> {
        let file = wantedURL(root: root)
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return [] }
        try? FileManager.default.removeItem(at: file)
        return Set(text.split(separator: "\n").map(String.init))
    }

    /// Clones a regular file without following symlinks, sharing its blocks on APFS. Falls back to constant-memory
    /// streaming copies when `clonefile` fails across volumes, sandboxes, or Data Protection classes, while preserving
    /// `ENOENT`, `EEXIST`, and `EDEADLK` errors directly for eviction/collision handling.
    public static func clone(_ source: URL, to destination: URL) throws {
        var sourceInfo = stat()
        if lstat(source.path, &sourceInfo) == 0, (sourceInfo.st_mode & S_IFMT) == S_IFLNK {
            throw POSIXError(.ELOOP)
        }
        if clonefile(source.path, destination.path, UInt32(CLONE_NOFOLLOW)) == 0 { return }
        let reason = errno
        guard reason == EXDEV || reason == ENOTSUP || reason == EPERM || reason == EACCES || reason == EINVAL else {
            throw POSIXError(POSIXErrorCode(rawValue: reason) ?? .EIO)
        }
        try copyFileExclusive(source, to: destination)
    }

    static func copyFileExclusive(_ source: URL, to destination: URL) throws {
        if copyfile(source.path, destination.path, nil, copyfile_flags_t(COPYFILE_DATA | COPYFILE_NOFOLLOW_SRC | COPYFILE_EXCL)) == 0 {
            return
        }
        let copyReason = errno
        if copyReason != EEXIST {
            try? FileManager.default.removeItem(at: destination)
        }
        guard copyReason == EPERM || copyReason == EACCES || copyReason == EINVAL || copyReason == ENOTSUP else {
            throw POSIXError(POSIXErrorCode(rawValue: copyReason) ?? .EIO)
        }
        do {
            try FileManager.default.copyItem(at: source, to: destination)
        } catch {
            let code = DataAreaItems.posixErrorCode(of: error) ?? POSIXErrorCode(rawValue: copyReason) ?? .EIO
            throw POSIXError(code)
        }
    }

    private static func isSymbolicLink(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFLNK
    }

    /// Clones what is downloaded of a conversation package, file by file (including `attachments/` and `files/`).
    /// An item that is not downloaded gets a placeholder, so Files can tell that the package is not whole.
    /// Symbolic links are never followed. Returns whether there are any undownloaded items.
    public static func clonePackage(_ source: URL, to destination: URL) throws -> Bool {
        let manager = FileManager.default
        try manager.createDirectory(at: destination, withIntermediateDirectories: true)
        try clone(ConversationPackage.jsonlURL(package: source), to: ConversationPackage.jsonlURL(package: destination))
        let attachments = source.appendingPathComponent(ConversationFileFormat.attachmentsDirectoryName, isDirectory: true)
        var isIncomplete = false
        var made = false
        func leaveOut(_ name: String, in folder: URL) throws {
            isIncomplete = true
            try Data().write(to: placeholderURL(for: folder.appendingPathComponent(name, isDirectory: false)))
        }
        for item in DataAreaItems.list(in: attachments) where !item.isDirectory {
            let folder = destination.appendingPathComponent(ConversationFileFormat.attachmentsDirectoryName, isDirectory: true)
            if !made {
                try manager.createDirectory(at: folder, withIntermediateDirectories: true)
                made = true
            }
            guard item.status == .downloaded else {
                try leaveOut(item.name, in: folder)
                continue
            }
            if isSymbolicLink(item.url) { continue }
            do {
                try clone(item.url, to: folder.appendingPathComponent(item.name, isDirectory: false))
            } catch {
                // Evicted since it was listed, or its download just replaced the placeholder.
                guard DataAreaItems.isEvictedOrMissing(error) else { throw error }
                try leaveOut(item.name, in: folder)
            }
        }

        let sourceFiles = ConversationPackage.filesURL(package: source)
        let destFiles = ConversationPackage.filesURL(package: destination)
        if !isSymbolicLink(sourceFiles) {
            switch DataAreaItems.status(of: sourceFiles) {
            case .missing:
                break
            case .notDownloaded:
                try leaveOut(ConversationFileFormat.filesDirectoryName, in: destination)
            case .downloaded:
                func cloneDirectory(_ srcDir: URL, to dstDir: URL) throws {
                    guard !isSymbolicLink(srcDir) else { return }
                    let entries: [DataAreaItem]
                    do {
                        entries = try DataAreaItems.contents(of: srcDir)
                    } catch {
                        guard DataAreaItems.isEvictedOrMissing(error) else { throw error }
                        try leaveOut(dstDir.lastPathComponent, in: dstDir.deletingLastPathComponent())
                        return
                    }
                    try manager.createDirectory(at: dstDir, withIntermediateDirectories: true)
                    for item in entries {
                        guard item.status == .downloaded else {
                            try leaveOut(item.name, in: dstDir)
                            continue
                        }
                        if isSymbolicLink(item.url) { continue }
                        if item.isDirectory {
                            try cloneDirectory(item.url, to: dstDir.appendingPathComponent(item.name, isDirectory: true))
                        } else {
                            do {
                                try clone(item.url, to: dstDir.appendingPathComponent(item.name, isDirectory: false))
                            } catch {
                                guard DataAreaItems.isEvictedOrMissing(error) else { throw error }
                                try leaveOut(item.name, in: dstDir)
                            }
                        }
                    }
                }
                try cloneDirectory(sourceFiles, to: destFiles)
            }
        }
        return isIncomplete
    }

    /// Puts `staging` at `destination` in one step, whatever is there now.
    public static func swap(_ staging: URL, into destination: URL) throws {
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if renamex_np(staging.path, destination.path, UInt32(RENAME_SWAP)) == 0 {
            // `staging` is the old one now.
            try? FileManager.default.removeItem(at: staging)
            return
        }
        guard errno == ENOENT, rename(staging.path, destination.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    public static func placeholderURL(for item: URL) -> URL {
        item.deletingLastPathComponent().appendingPathComponent(DataAreaItems.placeholderName(for: item.lastPathComponent), isDirectory: false)
    }
}

/// `copy.json`: whose data the copy holds and whether it is all there. Read by the extension.
public struct FilesCopyState: Codable, Equatable, Sendable {
    public static let currentVersion = 1

    /// Why a model is not in the copy.
    public struct RefusedModel: Codable, Equatable, Sendable {
        public enum Reason: String, Codable, Sendable { case keepsKey, damaged, unreadable }

        public var reason: Reason
        /// The model's name, when it does not contain the key.
        public var name: String?
        /// The system error, for `unreadable`.
        public var errorDomain: String?
        public var errorCode: Int?
        public var modifiedMs: Int64?

        public init(reason: Reason, name: String? = nil, errorDomain: String? = nil, errorCode: Int? = nil, modifiedMs: Int64? = nil) {
            self.reason = reason
            self.name = name
            self.errorDomain = errorDomain
            self.errorCode = errorCode
            self.modifiedMs = modifiedMs
        }
    }

    /// The system error that kept a conversation from being copied. A placeholder stands for it in `Conversations/`.
    public struct UnreadableConversation: Codable, Equatable, Sendable {
        public var errorDomain: String
        public var errorCode: Int

        public init(errorDomain: String, errorCode: Int) {
            self.errorDomain = errorDomain
            self.errorCode = errorCode
        }
    }

    public var version = Self.currentVersion
    public var areaId: String
    /// False until every item was looked at once, so a copy still being made never looks like all there is. An item that
    /// could not be copied is listed with its reason and does not hold this up.
    public var isComplete: Bool
    /// By file name.
    public var refusedModels: [String: RefusedModel] = [:]
    /// By file name (`.fdmm`).
    public var refusedSubscriptionModels: [String: RefusedModel] = [:]
    /// By path under `Conversations/`.
    public var unreadableConversations: [String: UnreadableConversation] = [:]

    enum CodingKeys: String, CodingKey {
        case version, areaId, isComplete, refusedModels, refusedSubscriptionModels, unreadableConversations
    }

    public init(areaId: String, isComplete: Bool) {
        self.areaId = areaId
        self.isComplete = isComplete
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decode(Int.self, forKey: .version)
        areaId = try c.decode(String.self, forKey: .areaId)
        isComplete = try c.decode(Bool.self, forKey: .isComplete)
        refusedModels = try c.decodeIfPresent([String: RefusedModel].self, forKey: .refusedModels) ?? [:]
        refusedSubscriptionModels = try c.decodeIfPresent([String: RefusedModel].self, forKey: .refusedSubscriptionModels) ?? [:]
        unreadableConversations = try c.decodeIfPresent([String: UnreadableConversation].self, forKey: .unreadableConversations) ?? [:]
    }

    public static func read(root: URL) -> FilesCopyState? {
        guard let data = try? Data(contentsOf: FilesCopy.stateURL(root: root)),
              let state = try? JSONDecoder().decode(FilesCopyState.self, from: data), state.version == currentVersion
        else { return nil }
        return state
    }

    public func write(root: URL) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: FilesCopy.stateURL(root: root), options: .atomic)
    }
}

/// `catalog.json`: what each item of the copy was made from. For the app only; without it everything is copied again.
public struct FilesCopyCatalog: Codable, Equatable, Sendable {
    public static let currentVersion = 1

    public struct Item: Codable, Equatable, Sendable {
        public enum State: String, Codable, Sendable {
            case copied
            /// Attachments are missing here because they are not downloaded.
            case incomplete
            case notDownloaded
            /// A model whose key was taken out of the copy.
            case cleaned
            /// Not handed out, or not readable. The reason is in `copy.json`.
            case refused
        }

        public var stamp: String
        public var state: State

        public init(stamp: String, state: State) {
            self.stamp = stamp
            self.state = state
        }
    }

    public var version = Self.currentVersion
    public var areaId: String
    /// By path under `Conversations/`.
    public var conversations: [String: Item] = [:]
    /// By file name (`.fdmodel`).
    public var models: [String: Item] = [:]
    /// By file name (`.fdmm`).
    public var subscriptionModels: [String: Item] = [:]

    enum CodingKeys: String, CodingKey {
        case version, areaId, conversations, models, subscriptionModels
    }

    public init(areaId: String) { self.areaId = areaId }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decode(Int.self, forKey: .version)
        areaId = try c.decode(String.self, forKey: .areaId)
        conversations = try c.decodeIfPresent([String: Item].self, forKey: .conversations) ?? [:]
        models = try c.decodeIfPresent([String: Item].self, forKey: .models) ?? [:]
        subscriptionModels = try c.decodeIfPresent([String: Item].self, forKey: .subscriptionModels) ?? [:]
    }

    public static func read(root: URL, areaId: String) -> FilesCopyCatalog? {
        guard let data = try? Data(contentsOf: FilesCopy.catalogURL(root: root)),
              let catalog = try? JSONDecoder().decode(FilesCopyCatalog.self, from: data),
              catalog.version == currentVersion, catalog.areaId == areaId
        else { return nil }
        return catalog
    }

    public func write(root: URL) throws {
        try JSONEncoder().encode(self).write(to: FilesCopy.catalogURL(root: root), options: .atomic)
    }
}

/// The id that ties the copy and the requests from Files to one iCloud account's data. A random one, kept in the app's
/// local state: the bytes of the account's token can differ for the same account (`DataAreaState.sameAccount(as:)`), so
/// nothing made from them would be stable.
public struct FilesAreaIdentity: Codable, Equatable, Sendable {
    public var id: String
    /// The iCloud data area the id was made for.
    public var state: DataAreaState
    public var folderName: String

    public static func fileURL(local: URL) -> URL { local.appendingPathComponent("files-area.json", isDirectory: false) }

    /// The id for the data area just opened (none for local data), and the one it replaces, when that was another account's.
    /// While sync is off or nobody is signed in the id waits: only another account ends it, so what the person did in
    /// Files is not lost when iCloud is away for a while. Throws when the id is there and cannot be read now: with a new one,
    /// what waits for the old one would never be carried out.
    public static func resolve(state: DataAreaState, folderName: String, local: URL) throws -> (id: String?, replaced: String?) {
        guard state.kind == .iCloud else { return (nil, nil) }
        let url = fileURL(local: local)
        let data: Data?
        do { data = try Data(contentsOf: url) } catch CocoaError.fileReadNoSuchFile { data = nil }
        let known = data.flatMap { try? JSONDecoder().decode(FilesAreaIdentity.self, from: $0) }
        if var known, known.folderName == folderName, known.state.sameAccount(as: state) {
            if known.state != state {
                known.state = state
                try LocalStateFiles.encoded(known).write(to: url, options: .atomic)
            }
            return (known.id, nil)
        }
        let new = FilesAreaIdentity(id: UUID().uuidString.lowercased(), state: state, folderName: folderName)
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        try LocalStateFiles.encoded(new).write(to: url, options: .atomic)
        return (new.id, known?.id)
    }
}
