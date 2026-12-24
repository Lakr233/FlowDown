#if !targetEnvironment(macCatalyst)

    import CryptoKit
    import FileProvider
    import Foundation
    import UniformTypeIdentifiers

    /// The one folder FlowDown shares with the Files app on iPhone and iPad.
    ///
    /// The File Provider extension (`FlowDownFileProvider`) shows this folder as the "FlowDown" location in Files,
    /// and the app reads and writes the very same files. It lives in the App Group container because the
    /// extension runs in its own process and cannot reach the app's Documents folder. The location is fixed by
    /// the File Provider API: a non-replicated domain keeps its files at
    /// `<document storage>/<pathRelativeToDocumentStorage>`, and the document storage of an extension whose
    /// `NSExtensionFileProviderDocumentGroup` is `group.wiki.qaq` is `<group container>/File Provider Storage`.
    enum SharedFiles {
        static let appGroupIdentifier = "group.wiki.qaq"
        static let documentStorageFolderName = "File Provider Storage"
        static let domainIdentifier = "FlowDown"
        static let domainPath = "FlowDown"
        static let mirrorDirectoryName = ".fp-mirror"
        /// Beside each item in the mirror: its identifier.
        static let mirrorIdentifierFileName = ".fp-id"

        static func mirrorURL(folderURL: URL) -> URL {
            folderURL.appendingPathComponent(mirrorDirectoryName, isDirectory: true)
        }

        static func documentStorageURL(containerURL: URL) -> URL {
            containerURL.appendingPathComponent(documentStorageFolderName, isDirectory: true)
        }

        static func folderURL(containerURL: URL) -> URL {
            documentStorageURL(containerURL: containerURL).appendingPathComponent(domainPath, isDirectory: true)
        }

        static func folderURL(fileManager: FileManager = .default) -> URL? {
            fileManager.containerURL(forSecurityApplicationGroupIdentifier: appGroupIdentifier).map { folderURL(containerURL: $0) }
        }

        /// Creates the shared folder when it is missing and returns it.
        @discardableResult
        static func prepareFolder(at url: URL, fileManager: FileManager = .default) throws -> URL {
            var isDirectory: ObjCBool = false
            if fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue { return url }
            try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }

        /// The app's localized product name (FlowDown, or its Chinese name in zh-Hans and zh-Hant), read from the
        /// bundle's InfoPlist strings.
        static func displayName(bundle: Bundle = .main, localization: String? = nil) -> String {
            let fallback = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String) ?? "FlowDown"
            guard let language = localization ?? bundle.preferredLocalizations.first,
                  let path = bundle.path(forResource: "InfoPlist", ofType: "strings", inDirectory: nil, forLocalization: language),
                  let table = NSDictionary(contentsOfFile: path),
                  let name = table["CFBundleDisplayName"] as? String,
                  !name.isEmpty
            else { return fallback }
            return name
        }
    }

    /// Converts between folder identifiers ("/" and "/Notes/a.txt") and File Provider item identifiers. The folder
    /// itself is the root container.
    enum SharedFilesIdentifiers {
        static func itemIdentifier(for path: String) -> NSFileProviderItemIdentifier {
            path == SharedFilesFolder.rootIdentifier ? .rootContainer : NSFileProviderItemIdentifier(path)
        }

        static func path(for itemIdentifier: NSFileProviderItemIdentifier) -> String? {
            if itemIdentifier == .rootContainer { return SharedFilesFolder.rootIdentifier }
            return itemIdentifier.rawValue.hasPrefix("/") ? itemIdentifier.rawValue : nil
        }
    }

    enum SharedFilesError: Error, Equatable {
        case noSuchItem(String)
        case collision(existing: String)
        case invalidName(String)
        case notADirectory(String)
        case invalidDestination(String)
    }

    /// One file or folder inside the shared folder.
    struct SharedFilesEntry: Equatable {
        let identifier: String
        let parentIdentifier: String
        let name: String
        let isDirectory: Bool
        let typeIdentifier: String
        let size: Int64
        let creationDate: Date?
        let modificationDate: Date?
        let childCount: Int?

        var isRoot: Bool { identifier == SharedFilesFolder.rootIdentifier }

        /// Changes whenever the item's content or metadata visible in Files changes.
        var version: String { "\(name)|\(contentVersionText)|\(childCount ?? -1)" }

        /// 32-byte digests, within the 128-byte limit of a File Provider item version component.
        var contentVersion: Data { Self.digest(contentVersionText) }
        var metadataVersion: Data { Self.digest(version) }

        private var contentVersionText: String {
            let modified = modificationDate.map { String(format: "%.6f", $0.timeIntervalSince1970) } ?? "-"
            return "\(isDirectory ? "d" : "f")|\(size)|\(modified)"
        }

        static func digest(_ text: String) -> Data { Data(SHA256.hash(data: Data(text.utf8))) }
    }

    /// Maps item identifiers to paths inside the shared folder and performs the operations Files asks for.
    ///
    /// Identifiers are the item's path relative to the folder with a leading slash ("/Notes/a.txt"); the folder
    /// itself is "/". The leading slash keeps them apart from the system's own container identifiers.
    struct SharedFilesFolder {
        static let rootIdentifier = "/"
        static let resourceKeys: Set<URLResourceKey> = [
            .isDirectoryKey, .isPackageKey, .contentTypeKey, .fileSizeKey, .totalFileSizeKey,
            .creationDateKey, .contentModificationDateKey,
        ]

        let root: URL
        var fileManager: FileManager = .default

        // MARK: Identifiers

        func identifier(for url: URL) -> String? {
            let base = Self.normalizedComponents(of: root)
            let components = Self.normalizedComponents(of: url)
            guard components.count >= base.count, Array(components.prefix(base.count)) == base else { return nil }
            let relative = components.dropFirst(base.count)
            guard !relative.contains(where: { $0 == "." || $0 == ".." }) else { return nil }
            if let first = relative.first, first.caseInsensitiveCompare(SharedFiles.mirrorDirectoryName) == .orderedSame {
                return nil
            }
            return relative.isEmpty ? Self.rootIdentifier : "/" + relative.joined(separator: "/")
        }

        func url(for identifier: String) -> URL? {
            guard identifier.hasPrefix("/") else { return nil }
            let parts = identifier.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            guard !parts.contains(where: { $0 == "." || $0 == ".." }) else { return nil }
            if let first = parts.first, first.caseInsensitiveCompare(SharedFiles.mirrorDirectoryName) == .orderedSame {
                return nil
            }
            return parts.reduce(root) { $0.appendingPathComponent($1) }
        }

        static func parentIdentifier(of identifier: String) -> String {
            guard identifier != rootIdentifier, let slash = identifier.lastIndex(of: "/") else { return rootIdentifier }
            let parent = String(identifier[..<slash])
            return parent.isEmpty ? rootIdentifier : parent
        }

        static func childIdentifier(named name: String, in parent: String) -> String {
            parent == rootIdentifier ? "/" + name : parent + "/" + name
        }

        /// Path components with the `/private` prefix of `/private/var` and `/private/tmp` removed, so both
        /// spellings of the same container path compare equal.
        static func normalizedComponents(of url: URL) -> [String] {
            var components = url.standardizedFileURL.pathComponents.filter { !$0.isEmpty }
            if components.count > 2, components[0] == "/", components[1] == "private", ["var", "tmp", "etc"].contains(components[2]) {
                components.remove(at: 1)
            }
            if components.count > 1, components.last == "/" { components.removeLast() }
            return components
        }

        // MARK: Reading

        func entry(for identifier: String) throws -> SharedFilesEntry {
            guard let url = url(for: identifier), fileManager.fileExists(atPath: url.path) else { throw SharedFilesError.noSuchItem(identifier) }
            return makeEntry(at: url, identifier: identifier)
        }

        /// The visible children of a folder. Hidden files (names starting with a dot) stay out of Files.
        func children(of identifier: String) throws -> [SharedFilesEntry] {
            guard let url = url(for: identifier) else { throw SharedFilesError.noSuchItem(identifier) }
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) else { throw SharedFilesError.noSuchItem(identifier) }
            guard isDirectory.boolValue else { throw SharedFilesError.notADirectory(identifier) }
            let names = try fileManager.contentsOfDirectory(atPath: url.path)
            return names.filter { !$0.hasPrefix(".") }.sorted().map { name in
                makeEntry(at: url.appendingPathComponent(name), identifier: Self.childIdentifier(named: name, in: identifier))
            }
        }

        /// Every visible item below the folder, parents before children.
        func allEntries() -> [SharedFilesEntry] {
            var result: [SharedFilesEntry] = []
            var pending = [Self.rootIdentifier]
            while let container = pending.popLast() {
                guard let children = try? children(of: container) else { continue }
                result.append(contentsOf: children)
                pending.append(contentsOf: children.filter { $0.isDirectory && !isPackage($0) }.map(\.identifier).reversed())
            }
            return result
        }

        func makeEntry(at url: URL, identifier: String) -> SharedFilesEntry {
            let values = try? url.resourceValues(forKeys: Self.resourceKeys)
            let isPackage = values?.isPackage ?? false
            let isDirectory = (values?.isDirectory ?? false) && !isPackage
            let type: UTType = isDirectory ? .folder : (values?.contentType ?? UTType(filenameExtension: url.pathExtension) ?? .data)
            var childCount: Int?
            if isDirectory {
                childCount = (try? fileManager.contentsOfDirectory(atPath: url.path))?.filter { !$0.hasPrefix(".") }.count
            }
            let size = Int64(values?.totalFileSize ?? values?.fileSize ?? 0)
            return SharedFilesEntry(
                identifier: identifier,
                parentIdentifier: Self.parentIdentifier(of: identifier),
                name: identifier == Self.rootIdentifier ? root.lastPathComponent : url.lastPathComponent,
                isDirectory: identifier == Self.rootIdentifier ? true : isDirectory,
                typeIdentifier: identifier == Self.rootIdentifier ? UTType.folder.identifier : type.identifier,
                size: isDirectory ? 0 : size,
                creationDate: values?.creationDate,
                modificationDate: values?.contentModificationDate,
                childCount: childCount,
            )
        }

        private func isPackage(_ entry: SharedFilesEntry) -> Bool {
            UTType(entry.typeIdentifier)?.conforms(to: .package) ?? false
        }

        // MARK: Changing

        func createDirectory(named name: String, in parent: String) throws -> SharedFilesEntry {
            let destination = try destinationURL(named: name, in: parent, replacing: nil)
            try coordinateWriting(destination.url, options: []) { coordinatedURL in
                try fileManager.createDirectory(at: coordinatedURL, withIntermediateDirectories: false)
            }
            return try entry(for: destination.identifier)
        }

        /// Copies a file or package into a folder under its own name.
        func importItem(at source: URL, into parent: String) throws -> SharedFilesEntry {
            let destination = try destinationURL(named: source.lastPathComponent, in: parent, replacing: nil)
            try coordinateReading(source, writing: destination.url) { coordinatedSource, coordinatedDestination in
                try fileManager.copyItem(at: coordinatedSource, to: coordinatedDestination)
            }
            return try entry(for: destination.identifier)
        }

        func rename(_ identifier: String, to name: String) throws -> SharedFilesEntry {
            try move(identifier, to: Self.parentIdentifier(of: identifier), newName: name)
        }

        func move(_ identifier: String, to parent: String, newName: String?) throws -> SharedFilesEntry {
            guard identifier != Self.rootIdentifier, let source = url(for: identifier), fileManager.fileExists(atPath: source.path) else {
                throw SharedFilesError.noSuchItem(identifier)
            }
            guard parent != identifier, !parent.hasPrefix(identifier + "/") else { throw SharedFilesError.invalidDestination(parent) }
            let name = newName ?? source.lastPathComponent
            let destination = try destinationURL(named: name, in: parent, replacing: identifier)
            guard destination.identifier != identifier else { return try entry(for: identifier) }
            if destination.identifier.caseInsensitiveCompare(identifier) == .orderedSame {
                // A case-only rename: coordinate the item and go through a temporary name so it also works on case-insensitive volumes.
                try coordinateWriting(source, options: .forMoving) { coordinatedSource, coordinator in
                    let target = coordinatedSource.deletingLastPathComponent().appendingPathComponent(name)
                    let temporary = coordinatedSource.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString)")
                    coordinator.item(at: coordinatedSource, willMoveTo: target)
                    try fileManager.moveItem(at: coordinatedSource, to: temporary)
                    try fileManager.moveItem(at: temporary, to: target)
                    coordinator.item(at: coordinatedSource, didMoveTo: target)
                }
            } else {
                try coordinateMoving(source, to: destination.url) { coordinatedSource, coordinatedDestination, coordinator in
                    coordinator.item(at: coordinatedSource, willMoveTo: coordinatedDestination)
                    try fileManager.moveItem(at: coordinatedSource, to: coordinatedDestination)
                    coordinator.item(at: coordinatedSource, didMoveTo: coordinatedDestination)
                }
            }
            return try entry(for: destination.identifier)
        }

        func delete(_ identifier: String) throws {
            guard identifier != Self.rootIdentifier, let url = url(for: identifier), fileManager.fileExists(atPath: url.path) else {
                throw SharedFilesError.noSuchItem(identifier)
            }
            try coordinateWriting(url, options: .forDeleting) { coordinatedURL in
                try fileManager.removeItem(at: coordinatedURL)
            }
        }

        private func coordinateWriting(
            _ url: URL,
            options: NSFileCoordinator.WritingOptions,
            _ body: (URL) throws -> Void,
        ) throws {
            try coordinateWriting(url, options: options) { coordinatedURL, _ in
                try body(coordinatedURL)
            }
        }

        private func coordinateWriting(
            _ url: URL,
            options: NSFileCoordinator.WritingOptions,
            _ body: (URL, NSFileCoordinator) throws -> Void,
        ) throws {
            let coordinator = NSFileCoordinator(filePresenter: nil)
            var coordinationError: NSError?
            var operationError: Error?
            coordinator.coordinate(writingItemAt: url, options: options, error: &coordinationError) { coordinatedURL in
                do {
                    try body(coordinatedURL, coordinator)
                } catch {
                    operationError = error
                }
            }
            if let coordinationError { throw coordinationError }
            if let operationError { throw operationError }
        }

        private func coordinateReading(
            _ source: URL,
            writing destination: URL,
            _ body: (URL, URL) throws -> Void,
        ) throws {
            let coordinator = NSFileCoordinator(filePresenter: nil)
            var coordinationError: NSError?
            var operationError: Error?
            coordinator.coordinate(
                readingItemAt: source,
                options: [],
                writingItemAt: destination,
                options: .forReplacing,
                error: &coordinationError,
            ) { coordinatedSource, coordinatedDestination in
                do {
                    try body(coordinatedSource, coordinatedDestination)
                } catch {
                    operationError = error
                }
            }
            if let coordinationError { throw coordinationError }
            if let operationError { throw operationError }
        }

        private func coordinateMoving(
            _ source: URL,
            to destination: URL,
            _ body: (URL, URL, NSFileCoordinator) throws -> Void,
        ) throws {
            let coordinator = NSFileCoordinator(filePresenter: nil)
            var coordinationError: NSError?
            var operationError: Error?
            coordinator.coordinate(
                writingItemAt: source,
                options: .forMoving,
                writingItemAt: destination,
                options: .forReplacing,
                error: &coordinationError,
            ) { coordinatedSource, coordinatedDestination in
                do {
                    try body(coordinatedSource, coordinatedDestination, coordinator)
                } catch {
                    operationError = error
                }
            }
            if let coordinationError { throw coordinationError }
            if let operationError { throw operationError }
        }

        /// Validates a new name inside a folder. Collisions compare names case-insensitively, as Files expects.
        func destinationURL(named name: String, in parent: String, replacing existing: String?) throws -> (url: URL, identifier: String) {
            guard Self.isValidName(name) else { throw SharedFilesError.invalidName(name) }
            if parent == Self.rootIdentifier, name.caseInsensitiveCompare(SharedFiles.mirrorDirectoryName) == .orderedSame {
                throw SharedFilesError.invalidName(name)
            }
            guard let parentURL = url(for: parent) else { throw SharedFilesError.noSuchItem(parent) }
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: parentURL.path, isDirectory: &isDirectory) else { throw SharedFilesError.noSuchItem(parent) }
            guard isDirectory.boolValue else { throw SharedFilesError.notADirectory(parent) }
            let siblings = (try? fileManager.contentsOfDirectory(atPath: parentURL.path)) ?? []
            if let clash = siblings.first(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) {
                let clashIdentifier = Self.childIdentifier(named: clash, in: parent)
                if clashIdentifier != existing { throw SharedFilesError.collision(existing: clashIdentifier) }
            }
            return (parentURL.appendingPathComponent(name), Self.childIdentifier(named: name, in: parent))
        }

        static func isValidName(_ name: String) -> Bool {
            !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\0") && name.utf8.count <= 255
        }
    }

    /// The state of one enumerated container, small enough to identify by a sync anchor.
    ///
    /// Sync anchors are limited to 500 bytes, so the anchor is a digest of the state; the enumerator keeps recent
    /// states in memory by anchor to report exact changes, and asks the system to start over when it no longer
    /// knows an anchor.
    struct SharedFilesSnapshot: Equatable {
        let versions: [String: String]

        init(entries: [SharedFilesEntry]) {
            var versions: [String: String] = [:]
            for entry in entries {
                versions[entry.identifier] = entry.version
            }
            self.versions = versions
        }

        var anchor: Data {
            var hasher = SHA256()
            for key in versions.keys.sorted() {
                hasher.update(data: Data("\(key)\u{1}\(versions[key] ?? "")\u{2}".utf8))
            }
            return Data(hasher.finalize())
        }

        /// Identifiers that are new or changed since `old`, and identifiers that are gone.
        func changes(since old: SharedFilesSnapshot) -> (updated: [String], deleted: [String]) {
            let updated = versions.filter { old.versions[$0.key] != $0.value }.keys.sorted()
            let deleted = old.versions.keys.filter { versions[$0] == nil }.sorted()
            return (updated, deleted)
        }
    }

    /// Keeps the last few enumerated states by anchor, shared by every enumerator in the process.
    final class SharedFilesSnapshotStore: @unchecked Sendable {
        static let shared = SharedFilesSnapshotStore()

        private let lock = NSLock()
        private var snapshots: [Data: SharedFilesSnapshot] = [:]
        private var order: [Data] = []
        private let capacity: Int

        init(capacity: Int = 64) { self.capacity = capacity }

        func remember(_ snapshot: SharedFilesSnapshot) -> Data {
            let anchor = snapshot.anchor
            lock.lock()
            defer { lock.unlock() }
            if snapshots[anchor] == nil { order.append(anchor) }
            snapshots[anchor] = snapshot
            while order.count > capacity {
                snapshots[order.removeFirst()] = nil
            }
            return anchor
        }

        func snapshot(for anchor: Data) -> SharedFilesSnapshot? {
            lock.lock()
            defer { lock.unlock() }
            return snapshots[anchor]
        }
    }

    /// Splits a listing into pages for Files. Page data is the sort order and the offset of the next page.
    enum SharedFilesPaging {
        enum Order: UInt8 {
            case name = 0
            case date = 1
        }

        static func sorted(_ entries: [SharedFilesEntry], by order: Order) -> [SharedFilesEntry] {
            switch order {
            case .name:
                entries.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            case .date:
                entries.sorted {
                    let lhs = $0.modificationDate ?? .distantPast
                    let rhs = $1.modificationDate ?? .distantPast
                    return lhs == rhs ? $0.name.localizedStandardCompare($1.name) == .orderedAscending : lhs > rhs
                }
            }
        }

        static func encode(order: Order, offset: Int) -> Data {
            var data = Data([0x46, 0x44, order.rawValue])
            withUnsafeBytes(of: UInt64(offset).bigEndian) { data.append(contentsOf: $0) }
            return data
        }

        static func decode(_ data: Data) -> (order: Order, offset: Int)? {
            let bytes = [UInt8](data)
            guard bytes.count == 11, bytes[0] == 0x46, bytes[1] == 0x44, let order = Order(rawValue: bytes[2]) else { return nil }
            let offset = bytes[3...].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
            return (order, Int(clamping: offset))
        }

        /// One page of a listing and the page data for the next one, or nil at the end.
        static func page(_ entries: [SharedFilesEntry], order: Order, offset: Int, size: Int) -> (items: [SharedFilesEntry], next: Data?) {
            let sortedEntries = sorted(entries, by: order)
            let start = min(max(offset, 0), sortedEntries.count)
            let end = min(start + max(size, 1), sortedEntries.count)
            return (Array(sortedEntries[start ..< end]), end < sortedEntries.count ? encode(order: order, offset: end) : nil)
        }
    }

#endif
