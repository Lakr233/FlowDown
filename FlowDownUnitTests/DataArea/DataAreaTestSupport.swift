import Foundation
import os
import Security
@testable import Storage
import Testing

/// A temporary device for the data area tests (step 3, commit 2): an `Application Support` of its own (`appSupport/`)
/// and an iCloud container (`container/`), so two sandboxes are two devices. `finish()` ends every test: each data area
/// the sandbox can hold is scanned (`DataAreaScan`: no hidden file, no reply draft, no list of deletions in it), what it
/// registered is unregistered, and the folder goes.
final class DataAreaSandbox: @unchecked Sendable {
    static let tokenA = Data("identity-token-of-account-a".utf8)
    static let tokenB = Data("identity-token-of-account-b".utf8)

    let folder: URL
    let directories: LocalDirectories
    let container: URL
    private var areas: [any DataArea] = []

    init(_ label: String) throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("fd-data-area-\(label)-\(UUID().uuidString)", isDirectory: true)
        directories = LocalDirectories(applicationSupport: folder.appendingPathComponent("appSupport", isDirectory: true))
        container = folder.appendingPathComponent("container", isDirectory: true)
        try FileManager.default.createDirectory(at: directories.applicationSupport, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
    }

    /// Runs `body` with a sandbox, then `finish()`.
    static func with(_ label: String, sourceLocation: SourceLocation = #_sourceLocation, _ body: (DataAreaSandbox) throws -> Void) throws {
        let sandbox = try DataAreaSandbox(label)
        defer { sandbox.finish(sourceLocation: sourceLocation) }
        try body(sandbox)
    }

    static func withAsync(_ label: String, sourceLocation: SourceLocation = #_sourceLocation, _ body: (DataAreaSandbox) async throws -> Void) async throws {
        let sandbox = try DataAreaSandbox(label)
        defer { sandbox.finish(sourceLocation: sourceLocation) }
        try await body(sandbox)
    }

    /// iCloud available (signed in with `token`, the container there) or not, and the user's sync setting.
    func environment(iCloud: Bool, token: Data = tokenA, syncEnabled: Bool, isDebug: Bool = false) -> DataAreaEnvironment {
        DataAreaEnvironment(ubiquityContainer: iCloud ? container : nil, ubiquityIdentityToken: iCloud ? token : nil, syncEnabled: syncEnabled, isDebug: isDebug)
    }

    /// `DataAreaSetup.run` for this device, its notifications not posted.
    @discardableResult
    func setup(_ environment: DataAreaEnvironment, versions: any DataAreaVersionProvider = FakeVersionProvider()) throws -> DataAreaSetup.Result {
        let result = try DataAreaSetup.run(environment: environment, directories: directories, versions: versions, post: false)
        track(result.area)
        return result
    }

    /// A data area of this sandbox registered as the app's (`DataAreaRegistry`), unregistered by `finish()`.
    func register(_ area: any DataArea) {
        DataAreaRegistry.register(area)
        track(area)
    }

    func track(_ area: any DataArea) { areas.append(area) }

    /// The data areas this device can have: `LocalData/`, and the container's `FlowDown/` and `FlowDown-Debug/`.
    var areaRoots: [URL] {
        [directories.localData, container.appendingPathComponent("FlowDown", isDirectory: true), container.appendingPathComponent("FlowDown-Debug", isDirectory: true)]
    }

    func finish(sourceLocation: SourceLocation = #_sourceLocation) {
        for root in areaRoots + areas.map(\.rootURL) where FileManager.default.fileExists(atPath: root.path) {
            let strays = DataAreaScan.strays(in: root)
            #expect(strays.isEmpty, "found in the data area \(root.lastPathComponent): \(strays)", sourceLocation: sourceLocation)
        }
        for area in areas {
            DataAreaRegistry.unregister(area)
            DataAreaRegistry.unregisterLocalState(forConversationsRoot: area.conversationsURL)
            DataAreaRegistry.unregisterIndexDirectory(forConversationsRoot: area.conversationsURL)
        }
        DataAreaRegistry.unregisterLocalState(forConversationsRoot: directories.legacyConversationsRoot)
        try? FileManager.default.removeItem(at: folder)
    }

    /// Bytes of every file under `folder` (relative path → bytes), hidden ones included: what a read-only data area must
    /// keep as it is.
    static func snapshot(of folder: URL) -> [String: Data] {
        guard let enumerator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isDirectoryKey], options: []) else { return [:] }
        var files: [String: Data] = [:]
        for case let url as URL in enumerator {
            guard (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true else { continue }
            files[DataAreaScan.relativePath(of: url, in: folder)] = (try? Data(contentsOf: url)) ?? Data()
        }
        return files
    }
}

/// The scan the tests end with (Ato's review of mapping v1, 二.中.1: it exists only in tests, on their temporary data
/// areas; the app never looks at names to decide what a file is): what must never be in a data area. A hidden file is
/// one, except an iCloud placeholder (`.<name>.icloud`), which is a file not downloaded yet; so are a reply draft and a
/// list of deletions, which are this device's (`Local/`).
enum DataAreaScan {
    static func strays(in root: URL) -> [String] {
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil, options: []) else { return [] }
        var found: [String] = []
        for case let url as URL in enumerator {
            let name = url.lastPathComponent
            let hidden = name.hasPrefix(".") && DataAreaItems.placeholderTarget(name) == nil
            let draft = name == FDConvStore.replyDraftsFolderName || name.contains("reply-draft")
            let list = name.contains("pending-deletions") || name.contains("pending-info-edits") || name.contains("attachment-cleanups") || name.contains("secret-failures") || name.contains("migration.json")
            let index = name == ConversationIndex.fileName || name.hasPrefix("\(ConversationIndex.fileName)-")
            if hidden || draft || list || index { found.append(relativePath(of: url, in: root)) }
        }
        return found.sorted()
    }

    static func relativePath(of url: URL, in folder: URL) -> String {
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        let top = folder.standardizedFileURL.resolvingSymlinksInPath().path + "/"
        return path.hasPrefix(top) ? String(path.dropFirst(top.count)) : path
    }
}

/// Conflict versions held in memory (`DataAreaVersionProvider`): what `NSFileVersion` gives on a device, for tests.
final class FakeVersionProvider: DataAreaVersionProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var versions: [String: [DataAreaConflictVersion]] = [:]
    private var removals: [(path: String, insideCoordinatedWrite: Bool)] = []

    func add(_ version: DataAreaConflictVersion, of url: URL) {
        lock.withLock { versions[url.standardizedFileURL.path, default: []].append(version) }
    }

    func conflictVersions(of url: URL) -> [DataAreaConflictVersion] {
        lock.withLock { versions[url.standardizedFileURL.path] ?? [] }
    }

    func removeConflictVersions(of url: URL) throws {
        let inside = DataAreaFiles.isInsideCoordinatedAccess
        lock.withLock {
            removals.append((url.standardizedFileURL.path, inside))
            versions[url.standardizedFileURL.path] = nil
        }
    }

    var removedInsideCoordinatedWrites: [Bool] { lock.withLock { removals.map(\.insideCoordinatedWrite) } }
}

/// In-memory Keychain backend (`KeychainBackend`) for testing `SecretStore` attributes, entitlement fallbacks,
/// delayed iCloud Keychain delivery, failure tracking, and service isolation without touching the host Keychain.
final class FakeKeychainBackend: KeychainBackend, @unchecked Sendable {
    struct EntryKey: Hashable, Sendable {
        let service: String
        let account: String
        let synchronizable: Bool
    }

    struct StoredItem: Equatable, Sendable {
        let data: Data
        let accessible: String
    }

    private struct State {
        var items: [EntryKey: StoredItem] = [:]
        var syncEntitlementError: OSStatus?
        var forcedWriteError: OSStatus?
        var forcedDeleteError: OSStatus?
        var readCount = 0
        var writeCount = 0
        var deleteCount = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var syncEntitlementError: OSStatus? {
        get { state.withLock { $0.syncEntitlementError } }
        set { state.withLock { $0.syncEntitlementError = newValue } }
    }

    var forcedWriteError: OSStatus? {
        get { state.withLock { $0.forcedWriteError } }
        set { state.withLock { $0.forcedWriteError = newValue } }
    }

    var forcedDeleteError: OSStatus? {
        get { state.withLock { $0.forcedDeleteError } }
        set { state.withLock { $0.forcedDeleteError = newValue } }
    }

    var readCount: Int { state.withLock { $0.readCount } }
    var writeCount: Int { state.withLock { $0.writeCount } }
    var deleteCount: Int { state.withLock { $0.deleteCount } }

    func storedItem(service: String, account: String, synchronizable: Bool) -> StoredItem? {
        state.withLock { $0.items[EntryKey(service: service, account: account, synchronizable: synchronizable)] }
    }

    func allEntries(forService service: String) -> [EntryKey: StoredItem] {
        state.withLock { $0.items.filter { $0.key.service == service } }
    }

    func setRaw(_ data: Data, service: String, account: String, synchronizable: Bool, accessible: String = SecretStore.defaultAccessible) {
        state.withLock {
            $0.items[EntryKey(service: service, account: account, synchronizable: synchronizable)] = StoredItem(data: data, accessible: accessible)
        }
    }

    func read(service: String, account: String, synchronizable: Bool) -> Result<Data?, KeychainError> {
        state.withLock { s in
            s.readCount += 1
            if synchronizable, let err = s.syncEntitlementError {
                return .failure(.syncEntitlementUnavailable(err))
            }
            return .success(s.items[EntryKey(service: service, account: account, synchronizable: synchronizable)]?.data)
        }
    }

    func write(_ data: Data, service: String, account: String, synchronizable: Bool, accessible: String) -> Result<Void, KeychainError> {
        state.withLock { s in
            s.writeCount += 1
            if synchronizable, let err = s.syncEntitlementError {
                return .failure(.syncEntitlementUnavailable(err))
            }
            if let err = s.forcedWriteError {
                return .failure(.osStatus(err))
            }
            s.items[EntryKey(service: service, account: account, synchronizable: synchronizable)] = StoredItem(data: data, accessible: accessible)
            return .success(())
        }
    }

    func delete(service: String, account: String, synchronizable: Bool) -> Result<Void, KeychainError> {
        state.withLock { s in
            s.deleteCount += 1
            if synchronizable, let err = s.syncEntitlementError {
                return .failure(.syncEntitlementUnavailable(err))
            }
            s.items.removeValue(forKey: EntryKey(service: service, account: account, synchronizable: synchronizable))
            return .success(())
        }
    }

    func deleteAll(service: String, synchronizable: Bool) -> Result<Void, KeychainError> {
        state.withLock { s in
            s.deleteCount += 1
            if synchronizable, let err = s.syncEntitlementError {
                return .failure(.syncEntitlementUnavailable(err))
            }
            if let err = s.forcedDeleteError {
                return .failure(.osStatus(err))
            }
            s.items = s.items.filter { !($0.key.service == service && $0.key.synchronizable == synchronizable) }
            return .success(())
        }
    }
}

/// Values noted from any thread.
final class DataAreaNotes<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Value] = []
    func add(_ value: Value) { lock.withLock { values.append(value) } }
    var all: [Value] { lock.withLock { values } }
}

enum DataAreaFixtures {
    static let creationMs: Int64 = 1_765_785_867_123

    static func newId() -> String { UUID().uuidString.lowercased() }

    static func entry(_ id: String, parent: String? = nil, ms: Int64 = creationMs + 1) -> ConversationEntry {
        ConversationEntry(id: id, parentId: parent, timestamp: ConversationTimestamp.string(milliseconds: ms), body: .sessionInfo(name: id))
    }

    /// A jsonl with the conversation's header and one entry per id, each under the one before.
    static func jsonl(id: String, entries: [String], creationMs: Int64 = creationMs) throws -> Data {
        var file = try ConversationFileWriter.newFile(header: PISessionHeader(id: id, timestamp: ConversationTimestamp.string(milliseconds: creationMs)))
        var parent: String?
        for (index, name) in entries.enumerated() {
            file = try ConversationFileWriter.appending(entry(name, parent: parent, ms: creationMs + Int64(index) + 1), to: file)
            parent = name
        }
        return file
    }

    /// A package under `root` at the conversation's path.
    @discardableResult
    static func package(id: String, entries: [String] = [], attachments: [String: Data] = [:], root: URL, creationMs: Int64 = creationMs) throws -> URL {
        let package = ConversationPackage.packageURL(root: root, conversationId: id, creationMilliseconds: creationMs)
        try ConversationPackage.write(jsonl: jsonl(id: id, entries: entries, creationMs: creationMs), attachments: attachments, to: package)
        return package
    }

    /// iOS 17's placeholder for `url` (`.<name>.icloud` beside it): the item is in iCloud, not on this device.
    @discardableResult
    static func placeholder(for url: URL) throws -> URL {
        let placeholder = url.deletingLastPathComponent().appendingPathComponent(DataAreaItems.placeholderName(for: url.lastPathComponent), isDirectory: false)
        try FileManager.default.createDirectory(at: placeholder.deletingLastPathComponent(), withIntermediateDirectories: true)
        // What iCloud writes there is a small property list; its bytes do not matter to the app.
        try PropertyListSerialization.data(fromPropertyList: ["NSURLNameKey": url.lastPathComponent, "NSURLFileSizeKey": 1234], format: .binary, options: 0).write(to: placeholder)
        return placeholder
    }

    static func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    /// Whether `url` is kept out of the device's backups, read from the disk (not a cached value).
    static func isExcludedFromBackup(_ url: URL) throws -> Bool {
        var fresh = URL(fileURLWithPath: url.path, isDirectory: true)
        fresh.removeAllCachedResourceValues()
        return try fresh.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup ?? false
    }

    /// Records a `DataAreaError.readOnly` thrown by `body`, and an issue for anything else.
    static func expectReadOnly(_ what: String, sourceLocation: SourceLocation = #_sourceLocation, _ body: () throws -> Void) {
        do {
            try body()
            Issue.record("\(what): written into a read-only data area", sourceLocation: sourceLocation)
        } catch let error as DataAreaError {
            if case .readOnly = error {} else { Issue.record("\(what): \(error)", sourceLocation: sourceLocation) }
        } catch {
            Issue.record("\(what): \(error)", sourceLocation: sourceLocation)
        }
    }
}
