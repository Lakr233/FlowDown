import CryptoKit
import Foundation
import os

/// FlowDown 6.0's data area (step 3, mapping section 一): the folder that holds the data, as files. It is either the
/// iCloud container's `FlowDown/` (`FlowDown-Debug/` in Debug builds; at the container's root, not in `Documents`, so
/// neither the Files app nor iCloud Drive shows it) or, when iCloud is not available or the user's sync setting is off,
/// `Application Support/FlowDown/LocalData/`, with the same layout:
///
///     format.json            {"version":1}
///     Conversations/         the `.fdconv` packages (`ConversationPackage`)
///     Deleted/               deletion markers
///
/// Nothing local to a device is ever kept in it (reply drafts, the list of deletions in progress, migration progress, the
/// index: `LocalDirectories`): iCloud syncs every file of the container, hidden ones too.
///
/// Every read and write of its files goes through `DataAreaFiles` (`NSFileCoordinator`, off the main thread). Its
/// folders are listed by their resource values, never by what the names look like (`DataAreaItems`): on iOS 17 a file
/// iCloud has not downloaded can show as a hidden placeholder, `.<name>.icloud`, which is a file not downloaded yet,
/// never a stray file to remove (Ato's review of mapping v1, 二.中.1).
///
/// Two of them side by side (the local one and the iCloud one) is what switching sync on or off merges (commit 6),
/// deletion markers included in both directions (二.中.2): `deletionMarkers()` lists them, placeholders included.
public protocol DataArea: AnyObject, Sendable {
    var kind: DataAreaKind { get }
    /// The data area's folder (`<container>/FlowDown`, `…/LocalData`).
    var rootURL: URL { get }
    /// `local`, or `icloud-<hash of the iCloud account's identity token>` (`DataAreaChooser.identity(token:)`): what the
    /// index is kept under, and how an account switch is noticed.
    var identity: String { get }
    /// The conflict versions iCloud keeps of a file (`NSFileVersion`); tests use a fake.
    var versions: any DataAreaVersionProvider { get }
    /// Whether this app may write here (`format.json`, `DataAreaFormat`).
    var access: DataAreaAccess { get set }
    /// Whether a file or package is here and downloaded (`DataAreaItems.status(of:)`).
    func status(of url: URL) -> DataAreaItemStatus
    /// Asks iCloud to download a file or package that is not downloaded; nothing for a local data area.
    func startDownloading(_ url: URL) throws
}

public enum DataAreaKind: String, Codable, Sendable {
    case iCloud = "icloud"
    case local
}

/// Whether the app may write in a data area.
public enum DataAreaAccess: Equatable, Sendable {
    case readWrite
    /// `format.json` names a newer format than this app writes (or cannot be read): nothing is written (`DataAreaFiles`
    /// refuses), so an older app never damages data a newer one wrote.
    case readOnly(formatVersion: Int?)

    public var isReadOnly: Bool { if case .readOnly = self { true } else { false } }
}

public enum DataAreaError: Error, Equatable, CustomStringConvertible {
    /// A write into a data area that is read-only (`DataAreaAccess.readOnly`).
    case readOnly(path: String, formatVersion: Int?)
    /// The file or package is in iCloud but not on this device yet; its download was asked for.
    case notDownloaded(path: String)
    /// A coordinated access inside another one on the same thread, which `NSFileCoordinator` can deadlock on.
    case nestedCoordination(path: String)

    public var description: String {
        switch self {
        case let .readOnly(path, version):
            "the data is in a newer format (\(version.map(String.init) ?? "unknown")) and is read only here: \(path)"
        case let .notDownloaded(path): "not downloaded from iCloud yet: \(path)"
        case let .nestedCoordination(path): "file access inside another one: \(path)"
        }
    }
}

public enum DataAreaItemStatus: Equatable, Sendable {
    case downloaded
    /// In iCloud, not on this device (a placeholder, or an evicted file).
    case notDownloaded
    case missing
}

/// One entry of a folder of a data area (`DataAreaItems.list(in:)`).
public struct DataAreaItem: Hashable, Sendable {
    /// Where the item is, under its own name (for a placeholder, the name it stands for, not `.<name>.icloud`).
    public let url: URL
    public var name: String { url.lastPathComponent }
    public let isDirectory: Bool
    public let status: DataAreaItemStatus
    /// Seen as iOS 17's `.<name>.icloud` placeholder: not downloaded; never removed, never a stray hidden file.
    public let isPlaceholder: Bool

    public init(url: URL, isDirectory: Bool, status: DataAreaItemStatus, isPlaceholder: Bool) {
        self.url = url
        self.isDirectory = isDirectory
        self.status = status
        self.isPlaceholder = isPlaceholder
    }
}

/// A conflict version of a file: another device's copy iCloud keeps beside the current one.
public struct DataAreaConflictVersion: Hashable, Sendable {
    public let id: String
    /// Where its bytes can be read (coordinated, as the file's).
    public let url: URL
    public let modificationDate: Date?
    public let savingComputer: String?

    public init(id: String, url: URL, modificationDate: Date?, savingComputer: String?) {
        self.id = id
        self.url = url
        self.modificationDate = modificationDate
        self.savingComputer = savingComputer
    }
}

/// The conflict versions of the files of a data area: `NSFileVersion` (`FileVersionProvider`), or a fake in tests.
public protocol DataAreaVersionProvider: AnyObject, Sendable {
    func conflictVersions(of url: URL) -> [DataAreaConflictVersion]
    /// Marks every conflict version of the file resolved and removes them (left, they use the user's iCloud space).
    /// Called inside a coordinated write of the file (`DataAreaFiles`).
    func removeConflictVersions(of url: URL) throws
    /// The same for `merged` alone: a version that came since, or could not be read, stays.
    func removeConflictVersions(_ merged: [DataAreaConflictVersion], of url: URL) throws
}

public extension DataAreaVersionProvider {
    /// For a provider that only removes all of them: nothing goes while one of them is not merged.
    func removeConflictVersions(_ merged: [DataAreaConflictVersion], of url: URL) throws {
        guard !merged.isEmpty, Set(conflictVersions(of: url)).isSubset(of: merged) else { return }
        try removeConflictVersions(of: url)
    }
}

/// `NSFileVersion`: the conflict versions iCloud keeps.
public final class FileVersionProvider: DataAreaVersionProvider {
    public init() {}

    public func conflictVersions(of url: URL) -> [DataAreaConflictVersion] {
        (NSFileVersion.unresolvedConflictVersionsOfItem(at: url) ?? []).map { version in
            DataAreaConflictVersion(
                id: version.url.path, url: version.url, modificationDate: version.modificationDate,
                savingComputer: version.localizedNameOfSavingComputer,
            )
        }
    }

    public func removeConflictVersions(of url: URL) throws {
        for version in NSFileVersion.unresolvedConflictVersionsOfItem(at: url) ?? [] {
            version.isResolved = true
        }
        try NSFileVersion.removeOtherVersionsOfItem(at: url)
    }

    public func removeConflictVersions(_ merged: [DataAreaConflictVersion], of url: URL) throws {
        for version in NSFileVersion.unresolvedConflictVersionsOfItem(at: url) ?? [] {
            guard merged.contains(where: { $0.id == version.url.path && $0.modificationDate == version.modificationDate }) else { continue }
            version.isResolved = true
            try version.remove()
        }
    }
}

public extension DataArea {
    var conversationsURL: URL { rootURL.appendingPathComponent(DataAreaLayout.conversations, isDirectory: true) }
    var deletedURL: URL { rootURL.appendingPathComponent(DataAreaLayout.deleted, isDirectory: true) }
    var modelsURL: URL { rootURL.appendingPathComponent(DataAreaLayout.models, isDirectory: true) }
    var mcpURL: URL { rootURL.appendingPathComponent(DataAreaLayout.mcp, isDirectory: true) }
    var templatesURL: URL { rootURL.appendingPathComponent(DataAreaLayout.templates, isDirectory: true) }
    var managedModelsURL: URL { rootURL.appendingPathComponent(DataAreaLayout.managedModels, isDirectory: true) }
    var formatURL: URL { rootURL.appendingPathComponent(DataAreaFormat.fileName, isDirectory: false) }

    /// The entries of a folder of the data area, placeholders as not downloaded (`DataAreaItems.list(in:)`).
    func items(in folder: URL) -> [DataAreaItem] { DataAreaItems.list(in: folder) }

    /// The deletion markers (`Deleted/`), downloaded or not: what a switch between the local and the iCloud data area
    /// carries both ways, so a conversation deleted on one side is not brought back by the other (commit 6).
    func deletionMarkers() -> [DataAreaItem] { items(in: deletedURL) }

    /// Conflict versions of a file of the data area.
    func conflictVersions(of url: URL) -> [DataAreaConflictVersion] { versions.conflictVersions(of: url) }

    /// Removes the conflict versions of a file (once merged into it), in a coordinated write of the file.
    func removeConflictVersions(of url: URL) throws {
        try DataAreaFiles.writing(url) { try versions.removeConflictVersions(of: $0) }
    }

    func contains(_ url: URL) -> Bool { DataAreaRegistry.isInside(url, folder: rootURL) }
}

public enum DataAreaLayout {
    public static let conversations = "Conversations"
    public static let deleted = ConversationPackage.deletedDirectoryName
    public static let models = "Models"
    public static let mcp = "MCP"
    public static let templates = "Templates"
    public static let managedModels = "ManagedModels"
    /// The iCloud container's folder of the data area: Debug builds keep theirs apart (iCloud Documents has no development
    /// environment, as CloudKit has), as the database does (`Objects+Debug`).
    public static func iCloudFolderName(isDebug: Bool) -> String { isDebug ? "FlowDown-Debug" : "FlowDown" }
}

/// What both kinds share: the access, behind a lock (read from every queue).
public class DataAreaBase: @unchecked Sendable {
    public let rootURL: URL
    public let identity: String
    public let versions: any DataAreaVersionProvider
    private let accessLock = OSAllocatedUnfairLock<DataAreaAccess>(initialState: .readWrite)

    init(rootURL: URL, identity: String, versions: any DataAreaVersionProvider) {
        self.rootURL = rootURL.standardizedFileURL
        self.identity = identity
        self.versions = versions
    }

    public var access: DataAreaAccess {
        get { accessLock.withLock { $0 } }
        set { accessLock.withLock { $0 = newValue } }
    }
}

/// The data area in `Application Support/FlowDown/LocalData/`: iCloud is not available, or sync is off. Nothing is
/// ever "not downloaded" here, and it stays in the device's backups (Ato, question 3).
public final class LocalDataArea: DataAreaBase, DataArea, @unchecked Sendable {
    public static let identity = "local"
    public var kind: DataAreaKind { .local }

    public init(rootURL: URL, versions: any DataAreaVersionProvider = FileVersionProvider()) {
        super.init(rootURL: rootURL, identity: Self.identity, versions: versions)
    }

    public func status(of url: URL) -> DataAreaItemStatus { DataAreaItems.status(of: url) }
    public func startDownloading(_: URL) throws {}
}

/// The data area in the iCloud container (`<container>/FlowDown/`).
public final class ICloudDataArea: DataAreaBase, DataArea, @unchecked Sendable {
    public var kind: DataAreaKind { .iCloud }
    /// Asks iCloud for a file (`FileManager.startDownloadingUbiquitousItem`); tests record the calls instead.
    private let download: @Sendable (URL) throws -> Void

    public init(
        rootURL: URL, identity: String, versions: any DataAreaVersionProvider = FileVersionProvider(),
        download: @escaping @Sendable (URL) throws -> Void = { try FileManager.default.startDownloadingUbiquitousItem(at: $0) },
    ) {
        self.download = download
        super.init(rootURL: rootURL, identity: identity, versions: versions)
    }

    public func status(of url: URL) -> DataAreaItemStatus { DataAreaItems.status(of: url) }
    public func startDownloading(_ url: URL) throws { try download(url) }
}

/// Listing the folders of a data area and telling whether an item is there and downloaded, from resource values
/// (`ubiquitousItemDownloadingStatus`); placeholders (`.<name>.icloud`, iOS 17) are the item they stand for, not
/// downloaded.
public enum DataAreaItems {
    static let placeholderSuffix = ".icloud"

    /// The name a placeholder stands for (`.<name>.icloud` → `<name>`); nil for any other name.
    public static func placeholderTarget(_ name: String) -> String? {
        guard name.hasPrefix("."), name.hasSuffix(placeholderSuffix), name.count > 1 + placeholderSuffix.count else { return nil }
        return String(name.dropFirst().dropLast(placeholderSuffix.count))
    }

    /// The placeholder's name for an item (`<name>` → `.<name>.icloud`).
    public static func placeholderName(for name: String) -> String { "." + name + placeholderSuffix }

    /// Whether the item is here and downloaded, here and not downloaded (an evicted file, or its placeholder beside it),
    /// or missing. Metadata only: nothing is read or downloaded. An item whose resource values cannot be read counts as
    /// here (reading it tells more), and the reason is logged.
    public static func status(of url: URL) -> DataAreaItemStatus {
        do { return try readStatus(of: url) } catch {
            logReadFailure(error, of: url)
            return .downloaded
        }
    }

    /// `status(of:)`, throwing when the item is there but its resource values cannot be read.
    public static func readStatus(of url: URL) throws -> DataAreaItemStatus {
        let manager = FileManager.default
        if manager.fileExists(atPath: url.path) {
            // Read fresh: a URL kept between looks (a session's package) caches its resource values, and a cached
            // "not downloaded" would never change.
            var fresh = url
            fresh.removeAllCachedResourceValues()
            let values = try fresh.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey])
            if values.isUbiquitousItem == true, values.ubiquitousItemDownloadingStatus == .notDownloaded { return .notDownloaded }
            return .downloaded
        }
        let placeholder = url.deletingLastPathComponent().appendingPathComponent(placeholderName(for: url.lastPathComponent), isDirectory: false)
        return manager.fileExists(atPath: placeholder.path) ? .notDownloaded : .missing
    }

    /// The entries of `folder`, each under its own name and with whether it is downloaded. A placeholder is listed as
    /// the item it stands for, not downloaded (once, even with the item beside it). Other hidden entries (`.DS_Store`, a
    /// file being written) are not items of the data area: left out, never removed. Empty when the folder cannot be read
    /// (`contents(of:)` tells).
    public static func list(in folder: URL) -> [DataAreaItem] {
        (try? contents(of: folder)) ?? []
    }

    /// `list(in:)`, throwing when the folder is not there or cannot be read.
    public static func contents(of folder: URL) throws -> [DataAreaItem] {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey]
        let urls = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys, options: [])
        var items: [String: DataAreaItem] = [:]
        for url in urls {
            let name = url.lastPathComponent
            if let target = placeholderTarget(name) {
                let item = DataAreaItem(url: folder.appendingPathComponent(target), isDirectory: false, status: .notDownloaded, isPlaceholder: true)
                if items[target] == nil { items[target] = item }
                continue
            }
            guard !name.hasPrefix(".") else { continue }
            let values: URLResourceValues?
            do { values = try url.resourceValues(forKeys: Set(keys)) } catch {
                logReadFailure(error, of: url)
                values = nil
            }
            let notDownloaded = values?.isUbiquitousItem == true && values?.ubiquitousItemDownloadingStatus == .notDownloaded
            items[name] = DataAreaItem(url: url, isDirectory: values?.isDirectory ?? false, status: notDownloaded ? .notDownloaded : .downloaded, isPlaceholder: false)
        }
        return items.values.sorted { $0.name < $1.name }
    }

    /// Runs `body` with this thread kept from blocking to materialize dataless iCloud files or folders while
    /// inspecting directory metadata.
    public static func withoutMaterializing<T>(_ body: () throws -> T) rethrows -> T {
        let previous = getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD)
        setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
        defer { setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, max(previous, 0)) }
        return try body()
    }

    /// Extracts the POSIX error code from either a top-level `POSIXError` or a `CocoaError` / `NSError`
    /// carrying an underlying `NSPOSIXErrorDomain` error (such as `FileManager.contentsOfDirectory` throwing
    /// `CocoaError` wrapping `EDEADLK` for an evicted iCloud directory under `withoutMaterializing`).
    public static func posixErrorCode(of error: Error) -> POSIXErrorCode? {
        if let posix = error as? POSIXError { return posix.code }
        let nsError = error as NSError
        if nsError.domain == NSPOSIXErrorDomain {
            return POSIXErrorCode(rawValue: Int32(nsError.code))
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
            return posixErrorCode(of: underlying)
        }
        return nil
    }

    /// Whether `error` reports an evicted dataless iCloud item (`EDEADLK`), unwrapped across `POSIXError` and `CocoaError`.
    public static func isEvicted(_ error: Error) -> Bool {
        posixErrorCode(of: error) == .EDEADLK
    }

    /// Whether `error` reports an evicted or raced-missing item (`EDEADLK` or `ENOENT`), unwrapped across `POSIXError` and `CocoaError`.
    public static func isEvictedOrMissing(_ error: Error) -> Bool {
        guard let code = posixErrorCode(of: error) else { return false }
        return code == .EDEADLK || code == .ENOENT
    }

    /// The items whose resource values could not be read, so each is logged once and not on every look.
    private static let loggedReadFailures = OSAllocatedUnfairLock<Set<String>>(initialState: [])

    private static func logReadFailure(_ error: Error, of url: URL) {
        let isNew = loggedReadFailures.withLock { $0.count < 500 && $0.insert(url.path).inserted }
        guard isNew else { return }
        Logger.database.errorFile("[Downloads] cannot read the iCloud state of \(ConversationDownloadRequester.name(url)), taken as downloaded: \(error.logCode)")
    }
}

/// The data areas the app uses now, and where the local state of a folder of conversations is kept: a write checks
/// whether it goes into a read-only data area (`DataAreaFiles`), and the store finds its reply drafts and the list of
/// deletions in progress beside, never inside, the data area (`FDConvStore.localStateFolder(forRoot:)`).
public enum DataAreaRegistry {
    private struct State {
        var areas: [any DataArea] = []
        /// Folder of conversations (standardized path) → its local state folder.
        var localFolders: [String: URL] = [:]
        /// Folder of conversations (standardized path) → its index cache root (`Application Support/FlowDown/Index/`).
        var indexFolders: [String: URL] = [:]
    }

    private static let state = OSAllocatedUnfairLock(initialState: State())

    public static func register(_ area: any DataArea) {
        state.withLock { state in
            state.areas.removeAll { $0.rootURL.path == area.rootURL.path }
            state.areas.append(area)
        }
    }

    public static func unregister(_ area: any DataArea) {
        state.withLock { $0.areas.removeAll { $0 === area } }
    }

    /// The registered data area `url` is in, if any.
    public static func area(containing url: URL) -> (any DataArea)? {
        let areas = state.withLock { $0.areas }
        return areas.last { isInside(url, folder: $0.rootURL) }
    }

    /// Throws `DataAreaError.readOnly` for a write into a read-only data area. Anywhere else (a folder that is not a data
    /// area: a test's, the local state) is writable.
    public static func checkWritable(_ url: URL) throws {
        guard let area = area(containing: url), case let .readOnly(version) = area.access else { return }
        throw DataAreaError.readOnly(path: url.path, formatVersion: version)
    }

    /// Keeps the local state of the conversations under `conversationsRoot` in `localFolder`.
    public static func registerLocalState(_ localFolder: URL, forConversationsRoot conversationsRoot: URL) {
        state.withLock { $0.localFolders[conversationsRoot.standardizedFileURL.path] = localFolder.standardizedFileURL }
    }

    public static func unregisterLocalState(forConversationsRoot conversationsRoot: URL) {
        state.withLock { _ = $0.localFolders.removeValue(forKey: conversationsRoot.standardizedFileURL.path) }
    }

    static func localFolder(forConversationsRoot root: URL) -> URL? {
        state.withLock { $0.localFolders[root.standardizedFileURL.path] }
    }

    public static func localFolder(for area: any DataArea) -> URL? {
        localFolder(forConversationsRoot: area.conversationsURL)
    }

    /// Keeps the index cache of the conversations under `conversationsRoot` in `indexFolder`.
    public static func registerIndexDirectory(_ indexFolder: URL, forConversationsRoot conversationsRoot: URL) {
        state.withLock { $0.indexFolders[conversationsRoot.standardizedFileURL.path] = indexFolder.standardizedFileURL }
    }

    public static func unregisterIndexDirectory(forConversationsRoot conversationsRoot: URL) {
        state.withLock { _ = $0.indexFolders.removeValue(forKey: conversationsRoot.standardizedFileURL.path) }
    }

    public static func indexDirectory(forConversationsRoot root: URL) -> URL? {
        state.withLock { $0.indexFolders[root.standardizedFileURL.path] }
    }

    static func isInside(_ url: URL, folder: URL) -> Bool {
        let top = folder.standardizedFileURL.path
        let path = url.standardizedFileURL.path
        return path == top || path.hasPrefix(top.hasSuffix("/") ? top : top + "/")
    }
}

public extension DataAreaChooser {
    /// `icloud-<the first 16 bytes of the SHA-256 of the archived identity token, in hex>`.
    static func identity(token: Data) -> String {
        "icloud-" + SHA256.hash(data: token).prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}
