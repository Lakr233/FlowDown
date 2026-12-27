#if !targetEnvironment(macCatalyst)

    import CoreFoundation
    import CryptoKit
    import Darwin
    import Dispatch
    import FileProvider
    #if FLOWDOWN_UNIT_TESTS
        @preconcurrency @testable import FlowDown
    #endif
    import Foundation
    import os
    import Storage
    import UniformTypeIdentifiers

    // MARK: - Shared Contract Constants & Bridge Models

    enum MappedFileProviderContract {
        static let appGroupIdentifier = FileProviderBridgeContract.appGroupIdentifier
        static let darwinDidChangeNotification = FileProviderBridgeContract.darwinDidChangeNotificationName

        static let flowDownFolderName = "FlowDown"
        static let localDataFolderName = "LocalData"
        static let localModelsFolderName = "Models.Local"
        static let bridgeStateFolderName = "FileProviderState"
        static let activeAreaFileName = "active-area.json"
        static let titlesFileName = "titles.json"
        static let localStateDirectoryName = "local-state"

        static let conversationUTTypeIdentifier = "wiki.qaq.fdconv"
        static let cloudModelUTTypeIdentifier = "wiki.qaq.fdmodel"
        static let subscriptionModelUTTypeIdentifier = "wiki.qaq.fdmm"
        static let localModelUTTypeIdentifier = LocalModel.packageTypeIdentifier
    }

    struct ActiveAreaBridgeRecord: Codable, Equatable, Sendable {
        var version: Int
        var kind: String // "icloud" | "local"
        var isDebug: Bool
        var iCloudFolderName: String // "FlowDown" | "FlowDown-Debug"
        var updatedAtMs: Int64
        var language: String? // The language FlowDown runs in; absent in older states
        var areaId: String? // Whose iCloud data it is; absent for local data and in older states

        init(
            version: Int = 1,
            kind: String,
            isDebug: Bool,
            iCloudFolderName: String,
            updatedAtMs: Int64,
            language: String? = nil,
            areaId: String? = nil,
        ) {
            self.version = version
            self.kind = kind
            self.isDebug = isDebug
            self.iCloudFolderName = iCloudFolderName
            self.updatedAtMs = updatedAtMs
            self.language = language
            self.areaId = areaId
        }
    }

    struct TitleBridgeEntry: Codable, Equatable, Sendable {
        var id: String
        var title: String
        /// `FileProviderConversationTitleEntry.isDate`.
        var isDate: Bool?
        var creationMs: Int64
        var modifiedMs: Int64

        init(id: String, title: String, creationMs: Int64, modifiedMs: Int64) {
            self.id = id
            self.title = title
            self.creationMs = creationMs
            self.modifiedMs = modifiedMs
        }
    }

    struct TitleBridgeFile: Codable, Equatable, Sendable {
        var version: Int
        var updatedAtMs: Int64
        var entries: [String: TitleBridgeEntry]

        init(version: Int = 1, updatedAtMs: Int64, entries: [String: TitleBridgeEntry]) {
            self.version = version
            self.updatedAtMs = updatedAtMs
            self.entries = entries
        }
    }

    // MARK: - Virtual Roots & Identifiers

    enum MappedRootKind: String, CaseIterable, Sendable {
        case conversations = "__fd_conversations__"
        case cloudModels = "__fd_cloud_models__"
        case subscriptionModels = "__fd_subscription_models__"
        case localModels = "__fd_local_models__"

        var itemIdentifier: NSFileProviderItemIdentifier {
            NSFileProviderItemIdentifier(rawValue)
        }
    }

    enum MappedItemID: Equatable, Hashable, Sendable {
        case local(String) // "/" or "/..."
        case virtualRoot(MappedRootKind)
        case conversationDir(String) // relativePath under Conversations/
        case conversationPackage(String) // relativePath under Conversations/ ending in .fdconv
        case conversationFolder(String) // relativePath of a package: what is in it, to look at
        case conversationFile(String, name: String) // relativePath of a package, and a name in its folder
        case conversationUserFile(package: String, subpath: String) // relativePath of a package, and a relative path inside files/
        case cloudModel(String) // <objectId>.fdmodel under Models/
        case subscriptionModel(String) // <objectId>.fdmm under ManagedModels/
        case localModel(String) // relativePath under Models.Local/

        static let convDirPrefix = FileProviderBridgeContract.conversationFolderPrefix
        static let convPkgPrefix = FileProviderBridgeContract.conversationPackagePrefix
        static let convFolderPrefix = FileProviderBridgeContract.conversationContentsPrefix
        static let convFilePrefix = "convfile:"
        static let convUserFilePrefix = "convuser:"
        static let cloudModelPrefix = "cmodel:"
        static let subscriptionModelPrefix = "smodel:"
        static let localModelPrefix = "lmodel:"

        var rawIdentifier: String {
            switch self {
            case let .local(path): path
            case let .virtualRoot(kind): kind.rawValue
            case let .conversationDir(rel): Self.convDirPrefix + rel
            case let .conversationPackage(rel): Self.convPkgPrefix + rel
            case let .conversationFolder(rel): Self.convFolderPrefix + rel
            case let .conversationFile(rel, name): Self.convFilePrefix + rel + "/" + name
            case let .conversationUserFile(package, subpath): Self.convUserFilePrefix + package + "/" + subpath
            case let .cloudModel(name): Self.cloudModelPrefix + name
            case let .subscriptionModel(name): Self.subscriptionModelPrefix + name
            case let .localModel(rel): Self.localModelPrefix + rel
            }
        }

        var itemIdentifier: NSFileProviderItemIdentifier {
            switch self {
            case let .local(path): SharedFilesIdentifiers.itemIdentifier(for: path)
            default: NSFileProviderItemIdentifier(rawIdentifier)
            }
        }

        var parent: MappedItemID {
            switch self {
            case let .local(path):
                return .local(SharedFilesFolder.parentIdentifier(of: path))
            case .virtualRoot:
                return .local(SharedFilesFolder.rootIdentifier)
            case let .conversationDir(rel), let .conversationPackage(rel), let .conversationFolder(rel):
                if let slash = rel.lastIndex(of: "/") {
                    let parentRel = String(rel[..<slash])
                    if !parentRel.isEmpty { return .conversationDir(parentRel) }
                }
                return .virtualRoot(.conversations)
            case let .conversationFile(rel, _):
                return .conversationFolder(rel)
            case let .conversationUserFile(package, subpath):
                if let slash = subpath.lastIndex(of: "/") {
                    let parentSub = String(subpath[..<slash])
                    if !parentSub.isEmpty { return .conversationUserFile(package: package, subpath: parentSub) }
                }
                return .conversationFolder(package)
            case .cloudModel:
                return .virtualRoot(.cloudModels)
            case .subscriptionModel:
                return .virtualRoot(.subscriptionModels)
            case let .localModel(rel):
                if let slash = rel.lastIndex(of: "/") {
                    let parentRel = String(rel[..<slash])
                    if !parentRel.isEmpty { return .localModel(parentRel) }
                }
                return .virtualRoot(.localModels)
            }
        }

        func isInside(_ folder: MappedItemID) -> Bool {
            var ancestor = parent
            while true {
                if ancestor == folder { return true }
                if ancestor == .local(SharedFilesFolder.rootIdentifier) { return false }
                ancestor = ancestor.parent
            }
        }

        static func parse(_ identifier: NSFileProviderItemIdentifier) -> MappedItemID? {
            if identifier == .rootContainer { return .local(SharedFilesFolder.rootIdentifier) }
            if identifier == .workingSet { return nil }
            return parse(raw: identifier.rawValue)
        }

        static func parse(raw: String) -> MappedItemID? {
            if raw.hasPrefix("/") {
                return .local(raw)
            }
            if let root = MappedRootKind(rawValue: raw) {
                return .virtualRoot(root)
            }
            if raw.hasPrefix(convDirPrefix) {
                let rel = String(raw.dropFirst(convDirPrefix.count))
                return isValidRelativePath(rel) ? .conversationDir(rel) : nil
            }
            if raw.hasPrefix(convPkgPrefix) {
                let rel = String(raw.dropFirst(convPkgPrefix.count))
                return isPackagePath(rel) ? .conversationPackage(rel) : nil
            }
            if raw.hasPrefix(convFolderPrefix) {
                let rel = String(raw.dropFirst(convFolderPrefix.count))
                return isPackagePath(rel) ? .conversationFolder(rel) : nil
            }
            if raw.hasPrefix(convFilePrefix) {
                let path = raw.dropFirst(convFilePrefix.count)
                guard let slash = path.lastIndex(of: "/") else { return nil }
                let rel = String(path[..<slash]), name = String(path[path.index(after: slash)...])
                return isPackagePath(rel) && !name.isEmpty && !name.hasPrefix(".") ? .conversationFile(rel, name: name) : nil
            }
            if raw.hasPrefix(convUserFilePrefix) {
                let rest = String(raw.dropFirst(convUserFilePrefix.count))
                let marker = ".\(ConversationFileFormat.packageExtension)/"
                guard let range = rest.range(of: marker, options: .caseInsensitive) else { return nil }
                let package = String(rest[..<rest.index(before: range.upperBound)])
                let subpath = String(rest[range.upperBound...])
                guard isPackagePath(package),
                      !package.split(separator: "/").dropLast().contains(where: { $0.lowercased().hasSuffix(".\(ConversationFileFormat.packageExtension)") }),
                      isValidRelativePath(subpath),
                      ConversationPackage.normalizedConversationFileRelativePath(subpath) == subpath
                else { return nil }
                return .conversationUserFile(package: package, subpath: subpath)
            }
            if raw.hasPrefix(cloudModelPrefix) {
                let fileName = String(raw.dropFirst(cloudModelPrefix.count))
                guard SmallFileKind.model.parseFileName(fileName) != nil else { return nil }
                return .cloudModel(fileName)
            }
            if raw.hasPrefix(subscriptionModelPrefix) {
                let fileName = String(raw.dropFirst(subscriptionModelPrefix.count))
                guard SmallFileKind.managedModel.parseFileName(fileName) != nil else { return nil }
                return .subscriptionModel(fileName)
            }
            if raw.hasPrefix(localModelPrefix) {
                let rel = String(raw.dropFirst(localModelPrefix.count))
                return isValidRelativePath(rel) && !isInsideLocalModelPackage(rel) ? .localModel(rel) : nil
            }
            return nil
        }

        /// Files shows a `.fdlm` package as one item: nothing inside it is an item of its own.
        private static func isInsideLocalModelPackage(_ rel: String) -> Bool {
            rel.split(separator: "/").dropLast().contains { LocalModel.isPackageName(String($0)) }
        }

        private static func isPackagePath(_ rel: String) -> Bool {
            isValidRelativePath(rel) && rel.lowercased().hasSuffix(".\(ConversationFileFormat.packageExtension)")
        }

        static func isValidRelativePath(_ rel: String) -> Bool {
            guard !rel.isEmpty, !rel.hasPrefix("/"), !rel.hasSuffix("/"), !rel.contains("\0"), !rel.contains("\\") else {
                return false
            }
            let parts = rel.split(separator: "/", omittingEmptySubsequences: false)
            guard !parts.isEmpty else { return false }
            for part in parts {
                if part.isEmpty || part == "." || part == ".." || part.hasPrefix(".") {
                    return false
                }
            }
            return true
        }
    }

    // MARK: - Mapped Entry, Snapshot & Paging

    struct MappedFileProviderEntry: Equatable, Sendable {
        let identifier: String
        let parentIdentifier: String
        let name: String
        let isDirectory: Bool
        let typeIdentifier: String
        let size: Int64
        let creationDate: Date?
        let modificationDate: Date?
        let childCount: Int?
        /// Nil for local items & folders (so Files does not show bogus cloud badges).
        /// Non-nil ONLY for ubiquitous iCloud file/package items.
        let isDownloaded: Bool?
        let isDownloading: Bool?
        let capabilities: NSFileProviderItemCapabilities
        /// Set when the last change another app wrote into the item could not be saved: the sentence that says why.
        var unsavedReason: String?

        var isRoot: Bool { identifier == SharedFilesFolder.rootIdentifier }

        var itemIdentifier: NSFileProviderItemIdentifier {
            SharedFilesIdentifiers.itemIdentifier(for: identifier)
        }

        var parentItemIdentifier: NSFileProviderItemIdentifier {
            SharedFilesIdentifiers.itemIdentifier(for: parentIdentifier)
        }

        var version: String {
            let dl = isDownloaded.map { $0 ? "1" : "0" } ?? "n"
            return "\(name)|\(contentVersionText)|\(childCount ?? -1)|\(dl)|\(capabilities.rawValue)|\(unsavedReason ?? "")"
        }

        var contentVersion: Data { SharedFilesEntry.digest(contentVersionText) }
        var metadataVersion: Data { SharedFilesEntry.digest(version) }

        private var contentVersionText: String {
            let modified = modificationDate.map { String(format: "%.6f", $0.timeIntervalSince1970) } ?? "-"
            let dl = isDownloaded.map { $0 ? "1" : "0" } ?? "n"
            return "\(isDirectory ? "d" : "f")|\(size)|\(modified)|\(dl)"
        }

        init(
            identifier: String,
            parentIdentifier: String,
            name: String,
            isDirectory: Bool,
            typeIdentifier: String,
            size: Int64,
            creationDate: Date?,
            modificationDate: Date?,
            childCount: Int?,
            isDownloaded: Bool? = nil,
            isDownloading: Bool? = nil,
            capabilities: NSFileProviderItemCapabilities,
        ) {
            self.identifier = identifier
            self.parentIdentifier = parentIdentifier
            self.name = name
            self.isDirectory = isDirectory
            self.typeIdentifier = typeIdentifier
            self.size = size
            self.creationDate = creationDate
            self.modificationDate = modificationDate
            self.childCount = childCount
            self.isDownloaded = isDownloaded
            self.isDownloading = isDownloading
            self.capabilities = capabilities
        }

        init(sharedEntry: SharedFilesEntry) {
            let caps: NSFileProviderItemCapabilities = if sharedEntry.isRoot {
                [.allowsContentEnumerating, .allowsAddingSubItems]
            } else if sharedEntry.isDirectory {
                [.allowsContentEnumerating, .allowsAddingSubItems, .allowsRenaming, .allowsReparenting, .allowsDeleting]
            } else {
                [.allowsReading, .allowsWriting, .allowsRenaming, .allowsReparenting, .allowsDeleting]
            }
            self.init(
                identifier: sharedEntry.identifier,
                parentIdentifier: sharedEntry.parentIdentifier,
                name: sharedEntry.name,
                isDirectory: sharedEntry.isDirectory,
                typeIdentifier: sharedEntry.typeIdentifier,
                size: sharedEntry.size,
                creationDate: sharedEntry.creationDate,
                modificationDate: sharedEntry.modificationDate,
                childCount: sharedEntry.childCount,
                isDownloaded: nil,
                isDownloading: nil,
                capabilities: caps,
            )
        }
    }

    struct MappedFilesSnapshot: Equatable, Sendable {
        let versions: [String: String]

        init(entries: [MappedFileProviderEntry]) {
            var map: [String: String] = [:]
            for entry in entries {
                map[entry.identifier] = entry.version
            }
            versions = map
        }

        private init(versions: [String: String]) {
            self.versions = versions
        }

        /// This state with what `old` knew inside `folders`, which could not be listed this time: what is in them counts
        /// as unchanged, not as deleted.
        func keeping(_ old: MappedFilesSnapshot, inside folders: [MappedItemID]) -> MappedFilesSnapshot {
            guard !folders.isEmpty else { return self }
            let kept = old.versions.filter { item in
                guard let id = MappedItemID.parse(raw: item.key) else { return false }
                return folders.contains { id.isInside($0) }
            }
            return MappedFilesSnapshot(versions: versions.merging(kept) { current, _ in current })
        }

        var anchor: Data {
            var hasher = SHA256()
            for key in versions.keys.sorted() {
                hasher.update(data: Data("\(key)\u{1}\(versions[key] ?? "")\u{2}".utf8))
            }
            return Data(hasher.finalize())
        }

        func changes(since old: MappedFilesSnapshot) -> (updated: [String], deleted: [String]) {
            let updated = versions.filter { old.versions[$0.key] != $0.value }.keys.sorted()
            let deleted = old.versions.keys.filter { versions[$0] == nil }.sorted()
            return (updated, deleted)
        }
    }

    final class MappedFilesSnapshotStore: @unchecked Sendable {
        static let shared = MappedFilesSnapshotStore()

        private let lock = NSLock()
        private var snapshots: [Data: MappedFilesSnapshot] = [:]
        private var order: [Data] = []
        private let capacity: Int

        init(capacity: Int = 64) { self.capacity = capacity }

        func remember(_ snapshot: MappedFilesSnapshot) -> Data {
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

        func snapshot(for anchor: Data) -> MappedFilesSnapshot? {
            lock.lock()
            defer { lock.unlock() }
            return snapshots[anchor]
        }
    }

    enum MappedFilesPaging {
        static func sorted(_ entries: [MappedFileProviderEntry], by order: SharedFilesPaging.Order) -> [MappedFileProviderEntry] {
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

        static func page(
            _ entries: [MappedFileProviderEntry],
            order: SharedFilesPaging.Order,
            offset: Int,
            size: Int,
        ) -> (items: [MappedFileProviderEntry], next: Data?) {
            let sortedEntries = sorted(entries, by: order)
            let start = min(max(offset, 0), sortedEntries.count)
            let end = min(start + max(size, 1), sortedEntries.count)
            return (Array(sortedEntries[start ..< end]), end < sortedEntries.count ? SharedFilesPaging.encode(order: order, offset: end) : nil)
        }
    }

    // MARK: - Errors

    enum MappedFileProviderError: Error, Equatable, CustomStringConvertible {
        case protectedItem(String)
        case unsupportedOperation(String)
        case invalidDocument(String)
        case plaintextSecretsRejected
        case serverUnreachable(String)
        /// Something of FlowDown's cannot be shown now; not the same as not being there.
        case unavailable(FilesReason)

        var description: String {
            switch self {
            case let .protectedItem(id): "Item cannot be modified or deleted: \(id)"
            case let .unsupportedOperation(reason): "Unsupported File Provider operation: \(reason)"
            case let .invalidDocument(reason): "Invalid document: \(reason)"
            case .plaintextSecretsRejected: "Cloud model file contains plaintext credentials and cannot be exposed or imported"
            case let .serverUnreachable(reason): "iCloud item is unavailable: \(reason)"
            case let .unavailable(reason): "Unavailable: \(reason.logText)"
            }
        }
    }

    // MARK: - Filename Sanitizer

    enum MappedFilenameSanitizer {
        static let maxUTF8Bytes = 120

        /// Sanitizes a human-readable title into a safe filename component:
        /// - NFC normalized
        /// - `/`, `:`, NUL, and control characters replaced with `-`
        /// - Leading `.` and leading/trailing spaces/dots stripped
        /// - Truncated safely on Character (grapheme cluster) boundary so the full filename is <= 120 UTF-8 bytes
        static func sanitize(
            title: String,
            fallbackStem: String,
            fileExtension: String,
            disambiguator: String? = nil,
            maxBytes: Int = maxUTF8Bytes,
        ) -> String {
            let extSuffix = fileExtension.isEmpty ? "" : ".\(fileExtension)"
            let disambigSuffix = disambiguator.flatMap { $0.isEmpty ? nil : " (\($0))" } ?? ""
            let reserved = extSuffix.utf8.count + disambigSuffix.utf8.count
            let budget = max(1, maxBytes - reserved)

            let cleanedTitle = cleanStem(title)
            let cleanedFallback = cleanStem(fallbackStem)
            let base = cleanedTitle.isEmpty ? (cleanedFallback.isEmpty ? "Untitled" : cleanedFallback) : cleanedTitle
            var truncated = truncateToUTF8Bytes(base, limit: budget)
            truncated = stripEdges(truncated)
            if truncated.isEmpty {
                truncated = truncateToUTF8Bytes(cleanedFallback.isEmpty ? "Untitled" : cleanedFallback, limit: budget)
                truncated = stripEdges(truncated)
            }
            if truncated.isEmpty {
                truncated = "Untitled"
            }
            return truncated + disambigSuffix + extSuffix
        }

        static func cleanStem(_ raw: String) -> String {
            let nfc = raw.precomposedStringWithCanonicalMapping
            var scalars = String.UnicodeScalarView()
            scalars.reserveCapacity(nfc.unicodeScalars.count)
            for scalar in nfc.unicodeScalars {
                if scalar == "/" || scalar == ":" || scalar.value == 0 || CharacterSet.controlCharacters.contains(scalar) {
                    scalars.append("-")
                } else {
                    scalars.append(scalar)
                }
            }
            return stripEdges(String(scalars))
        }

        static func stripEdges(_ value: String) -> String {
            var s = value
            while let first = s.first, first == "." || first.isWhitespace {
                s.removeFirst()
            }
            while let last = s.last, last == "." || last.isWhitespace {
                s.removeLast()
            }
            return s
        }

        static func truncateToUTF8Bytes(_ string: String, limit: Int) -> String {
            guard limit > 0 else { return "" }
            if string.utf8.count <= limit { return string }
            var result = ""
            var used = 0
            for ch in string {
                let count = ch.utf8.count
                if used + count > limit { break }
                result.append(ch)
                used += count
            }
            return result
        }

        /// Assigns deterministic, case-insensitively unique display filenames for siblings in a folder.
        static func assignDisplayNames<Key: Hashable & Comparable>(
            items: [(key: Key, title: String, fallbackStem: String, shortId: String)],
            fileExtension: String,
        ) -> [Key: String] {
            var baseByKey: [Key: String] = [:]
            var groups: [String: [Key]] = [:]
            for item in items {
                let name = sanitize(title: item.title, fallbackStem: item.fallbackStem, fileExtension: fileExtension)
                baseByKey[item.key] = name
                groups[name.lowercased(), default: []].append(item.key)
            }

            let itemsByKey = Dictionary(uniqueKeysWithValues: items.map { ($0.key, $0) })
            var finalByKey: [Key: String] = [:]
            var usedLower: Set<String> = []

            for item in items.sorted(by: { $0.key < $1.key }) {
                let baseName = baseByKey[item.key] ?? sanitize(title: item.title, fallbackStem: item.fallbackStem, fileExtension: fileExtension)
                let hasCollision = (groups[baseName.lowercased()]?.count ?? 0) > 1
                var candidate = hasCollision
                    ? sanitize(
                        title: item.title,
                        fallbackStem: item.fallbackStem,
                        fileExtension: fileExtension,
                        disambiguator: item.shortId,
                    )
                    : baseName
                if !usedLower.insert(candidate.lowercased()).inserted {
                    var suffix = 2
                    while true {
                        let next = sanitize(
                            title: item.title,
                            fallbackStem: item.fallbackStem,
                            fileExtension: fileExtension,
                            disambiguator: "\(itemsByKey[item.key]?.shortId ?? "dup")-\(suffix)",
                        )
                        if usedLower.insert(next.lowercased()).inserted {
                            candidate = next
                            break
                        }
                        suffix += 1
                    }
                }
                finalByKey[item.key] = candidate
            }
            return finalByKey
        }

        /// The names of the folders beside the packages `names`: the same without the extension. One that something else has
        /// (`others`: the real folders there, or a title that ends in `.fdconv`) gets a number.
        static func folderNames<Key: Hashable & Comparable>(besides names: [Key: String], others: [String]) -> [Key: String] {
            var used = Set((Array(names.values) + others).map { $0.lowercased() })
            var result: [Key: String] = [:]
            for (key, name) in names.sorted(by: { $0.key < $1.key }) {
                result[key] = numbered((name as NSString).deletingPathExtension, pathExtension: "", used: &used)
            }
            return result
        }

        /// The names of the pictures and files in a conversation's folder, in the order given: their own, a picture without
        /// one its date and time, and a number when it is taken. `reserved` holds lowercased top-level names already in `files/`.
        static func fileNames(
            of files: [ConversationAttachmentReference],
            reserved: Set<String> = [],
            timeZone: TimeZone = .current,
        ) -> [String] {
            var used = Set(reserved.map { $0.lowercased() })
            used.insert(ConversationFileFormat.jsonlFileName)
            return files.map { file in
                let name = fileName(of: file, timeZone: timeZone)
                let ext = (name as NSString).pathExtension
                // Too long to be one: it belongs to the name.
                let hasExtension = !ext.isEmpty && ext.utf8.count <= 20
                return numbered(hasExtension ? (name as NSString).deletingPathExtension : name, pathExtension: hasExtension ? ext : "", used: &used)
            }
        }

        private static func fileName(of file: ConversationAttachmentReference, timeZone: TimeZone) -> String {
            let stored = (file.file as NSString).pathExtension
            let name = cleanStem(file.name ?? "")
            let ext = (name as NSString).pathExtension
            let type = UTType(filenameExtension: ext).flatMap { $0.isDeclared ? $0 : nil }
            // A picture made or pasted in FlowDown is only called "Image" or "Generated Image", without an extension.
            if name.isEmpty || file.isPicture && type?.conforms(to: .image) != true {
                let date = Date(timeIntervalSince1970: TimeInterval(file.timestampMs ?? 0) / 1000)
                return ConversationAttachmentFile.dateFileName(date: date, pathExtension: stored, timeZone: timeZone)
            }
            if stored.isEmpty || stored == ConversationAttachmentFile.unknown.fileExtension { return name }
            // Kept as text whatever it was, and a PDF without its bytes cannot be opened as one.
            if stored == ConversationAttachmentFile.text.fileExtension {
                return ext.isEmpty || type?.conforms(to: .compositeContent) == true ? "\(name).\(stored)" : name
            }
            if type == UTType(filenameExtension: stored) { return name }
            return "\(file.isPicture ? (name as NSString).deletingPathExtension : name).\(stored)"
        }

        private static func numbered(_ stem: String, pathExtension: String, used: inout Set<String>) -> String {
            let ext = pathExtension.isEmpty ? "" : "." + pathExtension
            var number = 1
            while true {
                let end = (number == 1 ? "" : " \(number)") + ext
                let name = truncateToUTF8Bytes(stem, limit: maxUTF8Bytes - end.utf8.count) + end
                if used.insert(name.lowercased()).inserted { return name }
                number += 1
            }
        }
    }

    // MARK: - Configuration & Resolved Active Area

    struct MappedFileProviderConfig: Sendable {
        var sharedFolderURL: URL
        var mirrorRootURL: URL
        var localDataURL: URL
        var localModelsURL: URL
        var bridgeStateURL: URL
        /// The copy FlowDown keeps of the data in iCloud, which an extension cannot read itself.
        var copyURL: URL
        /// Where the changes to that data are written down for FlowDown.
        var requests: FilesRequestStore
        var darwinNotificationName: String
        var onDarwinNotify: (@Sendable () -> Void)?
        var now: @Sendable () -> Date
        /// The language to speak while FlowDown has not published its own.
        var localizationProvider: @Sendable () -> String?
        /// Where the extension's strings are.
        var textBundle: Bundle = .main
        var readModelFile: @Sendable (URL) throws -> Data = { try Data(contentsOf: $0) }
        var listFolder: @Sendable (URL) throws -> [DataAreaItem] = { try DataAreaItems.contents(of: $0) }

        var activeAreaFileURL: URL {
            bridgeStateURL.appendingPathComponent(MappedFileProviderContract.activeAreaFileName, isDirectory: false)
        }

        var titlesFileURL: URL {
            bridgeStateURL.appendingPathComponent(MappedFileProviderContract.titlesFileName, isDirectory: false)
        }

        var localStateURL: URL {
            bridgeStateURL.appendingPathComponent(MappedFileProviderContract.localStateDirectoryName, isDirectory: true)
        }

        static func live(sharedFolderURL: URL) -> MappedFileProviderConfig {
            let groupURL = FileManager.default.containerURL(
                forSecurityApplicationGroupIdentifier: MappedFileProviderContract.appGroupIdentifier,
            ) ?? sharedFolderURL.deletingLastPathComponent().deletingLastPathComponent()
            let flowDownDir = groupURL.appendingPathComponent(MappedFileProviderContract.flowDownFolderName, isDirectory: true)
            let notificationName = MappedFileProviderContract.darwinDidChangeNotification
            return MappedFileProviderConfig(
                sharedFolderURL: sharedFolderURL,
                mirrorRootURL: SharedFiles.mirrorURL(folderURL: sharedFolderURL),
                localDataURL: flowDownDir.appendingPathComponent(MappedFileProviderContract.localDataFolderName, isDirectory: true),
                localModelsURL: flowDownDir.appendingPathComponent(MappedFileProviderContract.localModelsFolderName, isDirectory: true),
                bridgeStateURL: flowDownDir.appendingPathComponent(MappedFileProviderContract.bridgeStateFolderName, isDirectory: true),
                copyURL: FilesCopy.rootURL(containerURL: groupURL),
                requests: FilesRequestStore(containerURL: groupURL),
                darwinNotificationName: notificationName,
                onDarwinNotify: {
                    let center = CFNotificationCenterGetDarwinNotifyCenter()
                    CFNotificationCenterPostNotification(
                        center,
                        CFNotificationName(notificationName as CFString),
                        nil,
                        nil,
                        true,
                    )
                },
                now: { Date() },
                localizationProvider: {
                    Bundle.main.preferredLocalizations.first ?? Locale.preferredLanguages.first
                },
            )
        }
    }

    /// Changes FlowDown has not carried out yet, by path or file name.
    struct WaitingChanges: Equatable, Sendable {
        var deleted: Set<String> = []
        var names: [String: String] = [:]
    }

    struct ResolvedDataArea: Equatable, Sendable {
        enum Root: Equatable, Sendable {
            case folder(URL)
            case unavailable(FilesReason)
        }

        let root: Root
        /// Set when `root` is FlowDown's copy of the data in iCloud.
        var copy: FilesCopyState?
        /// The changes waiting for FlowDown, read once for a listing that goes through many folders.
        var waitingConversations: WaitingChanges?
        var waitingModels: WaitingChanges?
        var waitingSubscriptionModels: WaitingChanges?

        /// Whether items can be not downloaded.
        var isUbiquitous: Bool { copy != nil }

        var rootURL: URL? {
            guard case let .folder(url) = root else { return nil }
            return url
        }

        var conversationsURL: URL? { rootURL?.appendingPathComponent(DataAreaLayout.conversations, isDirectory: true) }
        var modelsURL: URL? { rootURL?.appendingPathComponent(DataAreaLayout.models, isDirectory: true) }
        var managedModelsURL: URL? { rootURL?.appendingPathComponent(DataAreaLayout.managedModels, isDirectory: true) }
        var deletedURL: URL? { rootURL?.appendingPathComponent(DataAreaLayout.deleted, isDirectory: true) }

        /// A folder of the data area. Throws the reason when the data area cannot be used.
        func folder(_ name: String) throws -> URL {
            switch root {
            case let .folder(url): return url.appendingPathComponent(name, isDirectory: true)
            case let .unavailable(reason): throw MappedFileProviderError.unavailable(reason)
            }
        }
    }

    /// Everything for the working set, and the folders that could not be listed.
    struct MappedWorkingSet {
        var entries: [MappedFileProviderEntry] = []
        var unlisted: [MappedItemID] = []
    }

    // MARK: - Mapped File Provider Store

    /// Core mapped storage engine backing `FileProviderExtension`.
    ///
    /// Keeps existing `SharedFilesFolder` items intact at the root while exposing four virtual folders:
    /// - `__fd_conversations__` (Conversations, `.fdconv` packages with human-readable titles)
    /// - `__fd_cloud_models__` (Cloud Models, secret-guarded `.fdmodel` files)
    /// - `__fd_subscription_models__` (Subscription Models, zero-credential `.fdmm` files)
    /// - `__fd_local_models__` (Local MLX model folders under `Models.Local/`)
    final class MappedFileProviderStore: @unchecked Sendable {
        private static let logger = os.Logger(subsystem: "wiki.qaq.flow.FlowDownFileProvider", category: "FPMap")

        let config: MappedFileProviderConfig
        let sharedFolder: SharedFilesFolder
        private let workQueue = DispatchQueue(label: "wiki.qaq.flowdown.fp-mapping", qos: .userInitiated)

        private struct CacheState {
            var cachedArea: ResolvedDataArea?
            var activeAreaMtime: Date?
            var activeAreaCheckedAt: Date?
            var copyMtime: Date?
            var mirrorIdBySlotKey: [String: String] = [:]
            var slotLocks: [String: NSLock] = [:]
            var titles: (stamp: String, file: TitleBridgeFile?)?
            var scans: [String: (stamp: String, meta: ConversationScanMeta)] = [:]
            /// Virtual message attachment references per conversation jsonl (excluding large attachments stored in `files/`).
            var contents: [String: (stamp: String, references: [ConversationAttachmentReference])] = [:]
            var registeredLocalStateRoots: Set<String> = []
            /// By the folder's identifier.
            var listedNames: [String: ListedNames] = [:]
            var changeCount = 0
        }

        /// The names the files of a folder got when it was listed, and all they were made from.
        private struct ListedNames {
            let root: ResolvedDataArea.Root
            let copy: FilesCopyState?
            let waiting: WaitingChanges
            /// The stamp of every folder and file that was looked at, by path. Empty for one that is not there.
            let stamps: [String: String]
            /// By path or file name. A conversation's folder by its identifier.
            let names: [String: String]
        }

        private let cache = OSAllocatedUnfairLock(initialState: CacheState())
        /// For the whole process, which can have several stores one after the other.
        private static let loggedReasons = OSAllocatedUnfairLock<Set<String>>(initialState: [])

        private let unsaved: FilesUnsavedStore

        /// Goes up with every change made in Files.
        var changeCount: Int { cache.withLock { $0.changeCount } }

        init(config: MappedFileProviderConfig) {
            self.config = config
            unsaved = FilesUnsavedStore(stateFolder: config.bridgeStateURL)
            sharedFolder = SharedFilesFolder(root: config.sharedFolderURL)
        }

        // MARK: Active Area Resolution

        /// Invalidates cached area resolution so the next call re-reads `active-area.json` immediately.
        func invalidateAreaCache() {
            cache.withLock { state in
                state.cachedArea = nil
                state.activeAreaMtime = nil
                state.activeAreaCheckedAt = nil
                state.copyMtime = nil
            }
        }

        func resolveActiveArea(forceRefresh: Bool = false) -> ResolvedDataArea {
            let work: () -> ResolvedDataArea = {
                self.resolveActiveAreaOffMain(forceRefresh: forceRefresh)
            }
            if Thread.isMainThread {
                return workQueue.sync(execute: work)
            }
            return work()
        }

        private func resolveActiveAreaOffMain(forceRefresh: Bool) -> ResolvedDataArea {
            let now = config.now()
            func modified(_ url: URL) -> Date? {
                (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            }
            let fileMtime = modified(config.activeAreaFileURL)
            let copyMtime = modified(FilesCopy.stateURL(root: config.copyURL))

            if !forceRefresh {
                let hit = cache.withLock { state -> ResolvedDataArea? in
                    guard let cached = state.cachedArea,
                          let checkedAt = state.activeAreaCheckedAt,
                          now.timeIntervalSince(checkedAt) < 2.0,
                          state.activeAreaMtime == fileMtime, state.copyMtime == copyMtime
                    else { return nil }
                    return cached
                }
                if let hit { return hit }
            }

            let resolved: ResolvedDataArea
            do {
                let record = try publishedState()
                if record.kind.lowercased() == DataAreaKind.iCloud.rawValue {
                    // Only a whole copy of the data that is open now: never another account's, and never a part that looks
                    // like everything.
                    if let copy = FilesCopyState.read(root: config.copyURL), copy.isComplete, copy.areaId == record.areaId {
                        resolved = ResolvedDataArea(root: .folder(config.copyURL), copy: copy)
                    } else {
                        resolved = ResolvedDataArea(root: .unavailable(.notOpenedYet))
                    }
                } else {
                    resolved = Self.area(at: config.localDataURL)
                }
            } catch CocoaError.fileReadNoSuchFile {
                // Nothing published yet.
                resolved = ResolvedDataArea(root: hasLocalContent() ? .folder(config.localDataURL) : .unavailable(.notOpenedYet))
            } catch {
                // Published, but not readable. What is in LocalData may be left from before a switch to iCloud.
                resolved = ResolvedDataArea(root: .unavailable(.dataUnreadable(FilesErrorCause(error))))
            }

            if case let .unavailable(reason) = resolved.root { logOnce(reason) }
            if let conversationsURL = resolved.conversationsURL {
                registerLocalStateIfNeeded(forConversationsRoot: conversationsURL)
            }

            cache.withLock { state in
                state.cachedArea = resolved
                state.activeAreaMtime = fileMtime
                state.copyMtime = copyMtime
                state.activeAreaCheckedAt = now
            }
            return resolved
        }

        /// What FlowDown last published about itself.
        private func publishedState() throws -> ActiveAreaBridgeRecord {
            try JSONDecoder().decode(ActiveAreaBridgeRecord.self, from: Data(contentsOf: config.activeAreaFileURL))
        }

        /// Whether LocalData holds a conversation or a model. Its folders alone say nothing: they also stay after a switch to
        /// iCloud.
        private func hasLocalContent() -> Bool {
            let models = config.localDataURL.appendingPathComponent(DataAreaLayout.models, isDirectory: true)
            if DataAreaItems.list(in: models).contains(where: { SmallFileKind.model.parseFileName($0.name) != nil }) { return true }
            let managedModels = config.localDataURL.appendingPathComponent(DataAreaLayout.managedModels, isDirectory: true)
            if DataAreaItems.list(in: managedModels).contains(where: { SmallFileKind.managedModel.parseFileName($0.name) != nil }) { return true }
            let conversations = config.localDataURL.appendingPathComponent(DataAreaLayout.conversations, isDirectory: true)
            let items = FileManager.default.enumerator(at: conversations, includingPropertiesForKeys: nil)
            while let item = items?.nextObject() as? URL {
                if item.pathExtension.lowercased() == ConversationFileFormat.packageExtension { return true }
            }
            return false
        }

        /// The data area in `folder`. Its root is always there once FlowDown opened it, so a missing one is not an empty one.
        private static func area(at folder: URL) -> ResolvedDataArea {
            do {
                guard try isFolder(folder) else { throw CocoaError(.fileReadNoSuchFile) }
                return ResolvedDataArea(root: .folder(folder))
            } catch {
                return ResolvedDataArea(root: .unavailable(.dataUnreadable(FilesErrorCause(error))))
            }
        }

        /// Whether a folder is at `url`. Throws when that cannot be told, where `FileManager.fileExists` answers no.
        private static func isFolder(_ url: URL) throws -> Bool {
            var info = stat()
            let result = DataAreaItems.withoutMaterializing { stat(url.path, &info) == 0 ? 0 : errno }
            switch result {
            case 0: return info.st_mode & S_IFMT == S_IFDIR
            case ENOENT: return false
            default: throw POSIXError(POSIXErrorCode(rawValue: result) ?? .EIO)
            }
        }

        /// The items of a folder of the data area: none when the folder is not there. Throws the reason when it is there
        /// but cannot be listed.
        private func items(in folder: URL) throws -> [DataAreaItem] {
            do {
                guard try Self.isFolder(folder) else { return [] }
                return try config.listFolder(folder)
            } catch {
                let reason = FilesReason.dataUnreadable(FilesErrorCause(error))
                logOnce(reason)
                throw MappedFileProviderError.unavailable(reason)
            }
        }

        /// Logs a reason the first time it comes up, not on every look.
        private func logOnce(_ reason: FilesReason) {
            guard Self.loggedReasons.withLock({ $0.insert(reason.logText).inserted }) else { return }
            Self.logger.error("[FPMap] \(reason.logText, privacy: .public)")
        }

        private func registerLocalStateIfNeeded(forConversationsRoot conversationsURL: URL) {
            let key = conversationsURL.standardizedFileURL.path
            let needsRegistration = cache.withLock { state in
                state.registeredLocalStateRoots.insert(key).inserted
            }
            if needsRegistration {
                DataAreaRegistry.registerLocalState(config.localStateURL, forConversationsRoot: conversationsURL)
            }
        }

        /// Unregisters local-state entries installed by this store instance (useful in unit test teardown).
        func unregisterLocalStateRegistrations() {
            let paths = cache.withLock { state -> [String] in
                let all = Array(state.registeredLocalStateRoots)
                state.registeredLocalStateRoots.removeAll()
                return all
            }
            for path in paths {
                DataAreaRegistry.unregisterLocalState(forConversationsRoot: URL(fileURLWithPath: path, isDirectory: true))
            }
        }

        // MARK: Virtual Root Names (Collision-Safe)

        /// The extension's words, in the language FlowDown runs in. Read each time: FlowDown may change its language while
        /// this process lives.
        func text() -> FilesText {
            FilesText(language: (try? publishedState())?.language ?? config.localizationProvider(), bundle: config.textBundle)
        }

        func virtualRootDisplayNames() -> [MappedRootKind: String] {
            let text = text()
            let existingLocalNames = Set(
                ((try? sharedFolder.children(of: SharedFilesFolder.rootIdentifier)) ?? [])
                    .map { $0.name.lowercased() },
            )
            var used = existingLocalNames
            var result: [MappedRootKind: String] = [:]
            let tag = text.productName
            for kind in MappedRootKind.allCases {
                let base = text.folderName(kind)
                if used.insert(base.lowercased()).inserted {
                    result[kind] = base
                } else {
                    let tagged = "\(base) (\(tag))"
                    if used.insert(tagged.lowercased()).inserted {
                        result[kind] = tagged
                    } else {
                        var index = 2
                        while true {
                            let candidate = "\(base) (\(index))"
                            if used.insert(candidate.lowercased()).inserted {
                                result[kind] = candidate
                                break
                            }
                            index += 1
                        }
                    }
                }
            }
            return result
        }

        private func virtualRootEntry(for kind: MappedRootKind, area: ResolvedDataArea, names: [MappedRootKind: String]) -> MappedFileProviderEntry {
            // Unknown, not 0, while the data area cannot be read.
            let childCount: Int? = switch kind {
            case .conversations:
                area.conversationsURL.flatMap { countConversationFolderChildren(at: $0, relativeFolder: nil, area: area) }
            case .cloudModels:
                try? listCloudModelEntries(area: area).count
            case .subscriptionModels:
                try? listSubscriptionModelEntries(area: area).count
            case .localModels:
                try? listLocalModelChildren(relativePath: nil).count
            }
            return MappedFileProviderEntry(
                identifier: kind.rawValue,
                parentIdentifier: SharedFilesFolder.rootIdentifier,
                name: names[kind] ?? text().folderName(kind),
                isDirectory: true,
                typeIdentifier: UTType.folder.identifier,
                size: 0,
                creationDate: nil,
                modificationDate: nil,
                childCount: childCount,
                isDownloaded: nil,
                isDownloading: nil,
                capabilities: [.allowsContentEnumerating, .allowsAddingSubItems],
            )
        }

        // MARK: Reading Entries & Enumeration

        func entry(for identifier: NSFileProviderItemIdentifier) throws -> MappedFileProviderEntry {
            guard let id = MappedItemID.parse(identifier) else {
                throw SharedFilesError.noSuchItem(identifier.rawValue)
            }
            return try entry(for: id)
        }

        func entry(for id: MappedItemID) throws -> MappedFileProviderEntry {
            switch id {
            case let .local(path):
                let localEntry = try sharedFolder.entry(for: path)
                if path == SharedFilesFolder.rootIdentifier {
                    let baseCount = localEntry.childCount ?? 0
                    return MappedFileProviderEntry(
                        identifier: localEntry.identifier,
                        parentIdentifier: localEntry.parentIdentifier,
                        name: text().productName,
                        isDirectory: true,
                        typeIdentifier: UTType.folder.identifier,
                        size: 0,
                        creationDate: localEntry.creationDate,
                        modificationDate: localEntry.modificationDate,
                        childCount: baseCount + MappedRootKind.allCases.count,
                        isDownloaded: nil,
                        isDownloading: nil,
                        capabilities: [.allowsContentEnumerating, .allowsAddingSubItems],
                    )
                }
                return MappedFileProviderEntry(sharedEntry: localEntry)

            case let .virtualRoot(kind):
                let area = resolveActiveArea()
                return virtualRootEntry(for: kind, area: area, names: virtualRootDisplayNames())

            case let .conversationDir(rel):
                let area = resolveActiveArea()
                let dirURL = try area.folder(DataAreaLayout.conversations).appendingPathComponent(rel, isDirectory: true)
                return try DataAreaItems.withoutMaterializing {
                    try requireFolder(dirURL, of: id)
                    let values = try? dirURL.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
                    return MappedFileProviderEntry(
                        identifier: id.rawIdentifier,
                        parentIdentifier: id.parent.rawIdentifier,
                        name: dirURL.lastPathComponent,
                        isDirectory: true,
                        typeIdentifier: UTType.folder.identifier,
                        size: 0,
                        creationDate: area.copy == nil ? values?.creationDate : Self.date(ofFolder: rel),
                        modificationDate: area.copy == nil ? values?.contentModificationDate : Self.date(ofFolder: rel),
                        childCount: countConversationFolderChildren(at: dirURL, relativeFolder: rel, area: area),
                        isDownloaded: nil,
                        isDownloading: nil,
                        capabilities: [.allowsContentEnumerating, .allowsAddingSubItems],
                    )
                }

            case let .conversationFile(rel, name):
                guard let found = try conversationFolderVirtualEntries(rel, area: resolveActiveArea(), only: name).first else {
                    throw SharedFilesError.noSuchItem(id.rawIdentifier)
                }
                return found

            case let .conversationUserFile(package, subpath):
                return try conversationUserFileEntry(packageRel: package, subpath: subpath, area: resolveActiveArea())

            case .conversationPackage, .conversationFolder:
                let area = resolveActiveArea()
                let parent = id.parent
                let siblings = try children(of: parent, area: area)
                guard let found = siblings.first(where: { $0.identifier == id.rawIdentifier }) else {
                    throw SharedFilesError.noSuchItem(id.rawIdentifier)
                }
                return found

            case .cloudModel:
                let area = resolveActiveArea()
                let models = try listCloudModelEntries(area: area)
                guard let found = models.first(where: { $0.identifier == id.rawIdentifier }) else {
                    throw SharedFilesError.noSuchItem(id.rawIdentifier)
                }
                return found

            case .subscriptionModel:
                let area = resolveActiveArea()
                let models = try listSubscriptionModelEntries(area: area)
                guard let found = models.first(where: { $0.identifier == id.rawIdentifier }) else {
                    throw SharedFilesError.noSuchItem(id.rawIdentifier)
                }
                return found

            case let .localModel(rel):
                let url = config.localModelsURL.appendingPathComponent(rel)
                guard FileManager.default.fileExists(atPath: url.path) else {
                    throw SharedFilesError.noSuchItem(id.rawIdentifier)
                }
                return makeLocalModelEntry(at: url, relativePath: rel)
            }
        }

        /// What is in a folder the user opened.
        func children(of containerIdentifier: NSFileProviderItemIdentifier) throws -> [MappedFileProviderEntry] {
            guard let id = MappedItemID.parse(containerIdentifier) else {
                throw SharedFilesError.noSuchItem(containerIdentifier.rawValue)
            }
            return try children(of: id, area: areaForListing())
        }

        /// The data area as it is now, with the changes that wait.
        private func areaForListing() -> ResolvedDataArea {
            var area = resolveActiveArea(forceRefresh: true)
            area.waitingConversations = waitingChanges(in: area, kind: .conversation)
            area.waitingModels = waitingChanges(in: area, kind: .cloudModel)
            area.waitingSubscriptionModels = waitingChanges(in: area, kind: .subscriptionModel)
            return area
        }

        private func children(of id: MappedItemID, area: ResolvedDataArea) throws -> [MappedFileProviderEntry] {
            switch id {
            case let .local(path):
                let localChildren = try sharedFolder.children(of: path).map(MappedFileProviderEntry.init(sharedEntry:))
                guard path == SharedFilesFolder.rootIdentifier else { return localChildren }
                let names = virtualRootDisplayNames()
                let virtuals = MappedRootKind.allCases.map { virtualRootEntry(for: $0, area: area, names: names) }
                return localChildren + virtuals

            case let .virtualRoot(kind):
                switch kind {
                case .conversations:
                    return try listConversationDirectory(at: area.folder(DataAreaLayout.conversations), relativeFolder: nil, area: area)
                case .cloudModels:
                    return try listCloudModelEntries(area: area)
                case .subscriptionModels:
                    return try listSubscriptionModelEntries(area: area)
                case .localModels:
                    return try listLocalModelChildren(relativePath: nil)
                }

            case let .conversationDir(rel):
                let dirURL = try area.folder(DataAreaLayout.conversations).appendingPathComponent(rel, isDirectory: true)
                return try DataAreaItems.withoutMaterializing {
                    try requireFolder(dirURL, of: id)
                    return try listConversationDirectory(at: dirURL, relativeFolder: rel, area: area)
                }

            case let .conversationFolder(rel):
                return try conversationFolderEntries(rel, area: area)

            case let .conversationUserFile(package, subpath):
                return try listConversationUserDirectory(packageRel: package, subpath: subpath, area: area)

            case .conversationPackage, .conversationFile, .cloudModel, .subscriptionModel:
                throw SharedFilesError.notADirectory(id.rawIdentifier)

            case let .localModel(rel):
                let dirURL = config.localModelsURL.appendingPathComponent(rel)
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: dirURL.path, isDirectory: &isDir) else {
                    throw SharedFilesError.noSuchItem(id.rawIdentifier)
                }
                guard isDir.boolValue, !LocalModel.isPackageName(rel) else {
                    throw SharedFilesError.notADirectory(id.rawIdentifier)
                }
                return try listLocalModelChildren(relativePath: rel)
            }
        }

        /// Throws `noSuchItem` when the folder of `id` is not at `url`, or the reason when that cannot be told.
        private func requireFolder(_ url: URL, of id: MappedItemID) throws {
            do {
                guard try Self.isFolder(url) else { throw SharedFilesError.noSuchItem(id.rawIdentifier) }
            } catch let error as POSIXError {
                let reason = FilesReason.dataUnreadable(FilesErrorCause(error))
                logOnce(reason)
                throw MappedFileProviderError.unavailable(reason)
            }
        }

        /// Working-set enumeration (metadata-only). Never throws: what cannot be listed now
        /// is in `unlisted`.
        func workingSet() -> MappedWorkingSet {
            let area = areaForListing()
            var result = MappedWorkingSet()

            // 1. Existing shared folder entries
            result.entries.append(contentsOf: sharedFolder.allEntries().map(MappedFileProviderEntry.init(sharedEntry:)))

            // 2. Virtual roots
            let names = virtualRootDisplayNames()
            for kind in MappedRootKind.allCases {
                result.entries.append(virtualRootEntry(for: kind, area: area, names: names))
            }

            // Their trees, metadata-only
            var pending = MappedRootKind.allCases.map(MappedItemID.virtualRoot)
            while !pending.isEmpty {
                let folder = pending.removeFirst()
                do {
                    // What is in a conversation is not looked for here: search and recents would have each one twice, and every
                    // file would be read.
                    let kids = try autoreleasepool { try children(of: folder, area: area) }
                        .filter { !$0.identifier.hasPrefix(MappedItemID.convFolderPrefix) }
                    result.entries.append(contentsOf: kids)
                    pending.append(contentsOf: kids.filter(\.isDirectory).compactMap { MappedItemID.parse(raw: $0.identifier) })
                } catch MappedFileProviderError.unavailable {
                    result.unlisted.append(folder)
                } catch {
                    // Gone since its parent was listed.
                }
            }

            return result
        }

        /// Whether Files lists the item (a folder) rather than opens it (a file). Known also while the data area cannot be used.
        func isContainer(_ identifier: NSFileProviderItemIdentifier) throws -> Bool {
            do { return try entry(for: identifier).isDirectory } catch MappedFileProviderError.unavailable {
                switch MappedItemID.parse(identifier) {
                case .conversationDir, .conversationFolder: return true
                default: return false
                }
            }
        }

        /// Returns the real underlying directory URL to watch with `DispatchSourceFileSystemObject` when local on disk. While
        /// the data area cannot be used, that is the folder where FlowDown publishes its state.
        func watchableURL(for identifier: NSFileProviderItemIdentifier) -> URL? {
            guard let id = MappedItemID.parse(identifier) else { return nil }
            switch id {
            case .virtualRoot(.conversations), .virtualRoot(.cloudModels), .virtualRoot(.subscriptionModels),
                 .conversationDir, .conversationPackage, .conversationFolder, .conversationFile, .conversationUserFile,
                 .cloudModel, .subscriptionModel:
                if case .unavailable = resolveActiveArea().root { return config.bridgeStateURL }
            default: break
            }
            switch id {
            case let .local(path):
                return sharedFolder.url(for: path)
            case let .virtualRoot(kind):
                let area = resolveActiveArea()
                switch kind {
                case .conversations: return area.conversationsURL
                case .cloudModels: return area.modelsURL
                case .subscriptionModels: return area.managedModelsURL
                case .localModels: return config.localModelsURL
                }
            case let .conversationDir(rel):
                return resolveActiveArea().conversationsURL?.appendingPathComponent(rel, isDirectory: true)
            case let .conversationPackage(rel), let .conversationFolder(rel), let .conversationFile(rel, _):
                return resolveActiveArea().conversationsURL?.appendingPathComponent(rel, isDirectory: true)
            case let .conversationUserFile(package, subpath):
                guard let convRoot = resolveActiveArea().conversationsURL else { return nil }
                let packageURL = convRoot.appendingPathComponent(package, isDirectory: true)
                if let url = ConversationPackage.conversationFileURL(package: packageURL, relativePath: subpath),
                   FileManager.default.fileExists(atPath: url.path)
                {
                    return url
                }
                return packageURL
            case let .cloudModel(fileName):
                return resolveActiveArea().modelsURL?.appendingPathComponent(fileName, isDirectory: false)
            case let .subscriptionModel(fileName):
                return resolveActiveArea().managedModelsURL?.appendingPathComponent(fileName, isDirectory: false)
            case let .localModel(rel):
                return config.localModelsURL.appendingPathComponent(rel)
            }
        }

        // MARK: URL <-> Persistent Identifier Mapping (inside documentStorageURL/.fp-mirror)

        /// The name `entry(for:)` would find for `key`, without listing `folder` again: Files asks for the address of every
        /// row it shows. Nil when the folder was not listed yet or something the names were made from is not as it was then.
        private func listedName(of key: String, inside folder: MappedItemID, kind: WaitingKind) -> String? {
            guard let listed = cache.withLock({ $0.listedNames[folder.rawIdentifier] }), let name = listed.names[key] else { return nil }
            let area = resolveActiveArea()
            guard listed.root == area.root, listed.copy == area.copy, listed.waiting == waitingChanges(in: area, kind: kind) else { return nil }
            let isUnchanged = DataAreaItems.withoutMaterializing {
                listed.stamps.allSatisfy { Self.stamp(URL(fileURLWithPath: $0.key, isDirectory: false)) ?? "" == $0.value }
            }
            return isUnchanged ? name : nil
        }

        /// Nil when the folder could not be listed or its names may change without a trace.
        private func remember(_ names: ListedNames?, inside folder: String) {
            cache.withLock { state in
                if state.listedNames.count >= 1000 { state.listedNames = [:] }
                state.listedNames[folder] = names
            }
        }

        func urlForItem(withPersistentIdentifier identifier: NSFileProviderItemIdentifier) -> URL? {
            guard let id = MappedItemID.parse(identifier) else { return nil }
            switch id {
            case let .local(path):
                return sharedFolder.url(for: path)

            case let .virtualRoot(kind):
                let slot = mirrorSlotDirectory(category: "vroot", key: kind.rawValue)
                let name = virtualRootDisplayNames()[kind] ?? kind.rawValue
                rememberMirrorSlot(category: "vroot", hash: Self.sha256Hex(kind.rawValue), identifier: id.rawIdentifier, slotDirectory: slot, persistSidecar: false)
                return slot.appendingPathComponent(name, isDirectory: true)

            case let .conversationDir(rel):
                let slot = mirrorSlotDirectory(category: "convdir", key: rel)
                let leaf = (rel as NSString).lastPathComponent
                rememberMirrorSlot(category: "convdir", hash: Self.sha256Hex(rel), identifier: id.rawIdentifier, slotDirectory: slot, persistSidecar: false)
                return slot.appendingPathComponent(leaf, isDirectory: true)

            case let .conversationPackage(rel):
                let hash = Self.sha256Hex(rel)
                let slot = mirrorSlotDirectory(category: "conv", key: rel)
                let fileName: String = listedName(of: rel, inside: id.parent, kind: .conversation) ?? (try? entry(for: id).name) ?? (rel as NSString).lastPathComponent
                rememberMirrorSlot(category: "conv", hash: hash, identifier: id.rawIdentifier, slotDirectory: slot, persistSidecar: false)
                return slot.appendingPathComponent(fileName, isDirectory: false)

            case let .conversationFolder(rel):
                let slot = mirrorSlotDirectory(category: "convfold", key: rel)
                let name = listedName(of: id.rawIdentifier, inside: id.parent, kind: .conversation) ?? (try? entry(for: id).name)
                    ?? ((rel as NSString).lastPathComponent as NSString).deletingPathExtension
                rememberMirrorSlot(category: "convfold", hash: Self.sha256Hex(rel), identifier: id.rawIdentifier, slotDirectory: slot, persistSidecar: false)
                return slot.appendingPathComponent(name, isDirectory: true)

            case let .conversationFile(rel, name):
                let slot = mirrorSlotDirectory(category: "convfile", key: rel)
                rememberMirrorSlot(category: "convfile", hash: Self.sha256Hex(rel), identifier: id.parent.rawIdentifier, slotDirectory: slot, persistSidecar: false)
                return slot.appendingPathComponent(name, isDirectory: false)

            case let .conversationUserFile(package, subpath):
                let key = "\(package)/\(subpath)"
                let hash = Self.sha256Hex(key)
                let slot = mirrorSlotDirectory(category: "convuser", key: key)
                let leaf = (subpath as NSString).lastPathComponent
                rememberMirrorSlot(category: "convuser", hash: hash, identifier: id.rawIdentifier, slotDirectory: slot, persistSidecar: false)
                let isDir: Bool = {
                    guard let convRoot = resolveActiveArea().conversationsURL,
                          let fileURL = ConversationPackage.conversationFileURL(
                              package: convRoot.appendingPathComponent(package, isDirectory: true),
                              relativePath: subpath,
                          )
                    else { return false }
                    var flag: ObjCBool = false
                    return FileManager.default.fileExists(atPath: fileURL.path, isDirectory: &flag) && flag.boolValue
                }()
                return slot.appendingPathComponent(leaf, isDirectory: isDir)

            case let .cloudModel(fileName):
                let hash = Self.sha256Hex(fileName)
                let slot = mirrorSlotDirectory(category: "cmodel", key: fileName)
                let displayName: String = listedName(of: fileName, inside: id.parent, kind: .cloudModel) ?? (try? entry(for: id).name) ?? fileName
                rememberMirrorSlot(category: "cmodel", hash: hash, identifier: id.rawIdentifier, slotDirectory: slot, persistSidecar: false)
                return slot.appendingPathComponent(displayName, isDirectory: false)

            case let .subscriptionModel(fileName):
                let hash = Self.sha256Hex(fileName)
                let slot = mirrorSlotDirectory(category: "smodel", key: fileName)
                let displayName: String = listedName(of: fileName, inside: id.parent, kind: .subscriptionModel) ?? (try? entry(for: id).name) ?? fileName
                rememberMirrorSlot(category: "smodel", hash: hash, identifier: id.rawIdentifier, slotDirectory: slot, persistSidecar: false)
                return slot.appendingPathComponent(displayName, isDirectory: false)

            case let .localModel(rel):
                let hash = Self.sha256Hex(rel)
                let slot = mirrorSlotDirectory(category: "lmodel", key: rel)
                let leaf = (rel as NSString).lastPathComponent
                rememberMirrorSlot(category: "lmodel", hash: hash, identifier: id.rawIdentifier, slotDirectory: slot, persistSidecar: false)
                return slot.appendingPathComponent(leaf, isDirectory: false)
            }
        }

        func persistentIdentifierForItem(at url: URL) -> NSFileProviderItemIdentifier? {
            if let localPath = sharedFolder.identifier(for: url) {
                return SharedFilesIdentifiers.itemIdentifier(for: localPath)
            }
            guard let (category, hash) = parseMirrorSlot(for: url) else { return nil }
            let slotKey = "\(category)/\(hash)"
            if let cached = cache.withLock({ $0.mirrorIdBySlotKey[slotKey] }),
               let parsed = MappedItemID.parse(raw: cached)
            {
                return Self.item(parsed, inSlotOf: category, at: url).itemIdentifier
            }
            let slotDir = config.mirrorRootURL
                .appendingPathComponent(category, isDirectory: true)
                .appendingPathComponent(hash, isDirectory: true)
            let sidecarURL = slotDir.appendingPathComponent(SharedFiles.mirrorIdentifierFileName, isDirectory: false)
            if let raw = try? String(contentsOf: sidecarURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
               let parsed = MappedItemID.parse(raw: raw)
            {
                cache.withLock { $0.mirrorIdBySlotKey[slotKey] = raw }
                return Self.item(parsed, inSlotOf: category, at: url).itemIdentifier
            }
            // Cold-start fallback: scan active area items to match sha256(key) == hash.
            if let recovered = recoverIdentifierByHash(category: category, hash: hash) {
                cache.withLock { $0.mirrorIdBySlotKey[slotKey] = recovered.rawIdentifier }
                return Self.item(recovered, inSlotOf: category, at: url).itemIdentifier
            }
            return nil
        }

        /// The files of a conversation share the slot of their folder, each under its own name, so that the item of an address
        /// is found again without reading a conversation.
        private static func item(_ slot: MappedItemID, inSlotOf category: String, at url: URL) -> MappedItemID {
            guard category == "convfile", case let .conversationFolder(rel) = slot else { return slot }
            return .conversationFile(rel, name: url.lastPathComponent.precomposedStringWithCanonicalMapping)
        }

        private static let mirrorStampSidecarName = ".fp-stamp"

        private static func isMirrorMetadataSidecarName(_ name: String) -> Bool {
            name == mirrorStampSidecarName
                || name == SharedFiles.mirrorIdentifierFileName
                || name.hasPrefix(".stage-")
        }

        private func mirrorSlotDirectory(category: String, key: String) -> URL {
            config.mirrorRootURL
                .appendingPathComponent(category, isDirectory: true)
                .appendingPathComponent(Self.sha256Hex(key), isDirectory: true)
        }

        private func rememberMirrorSlot(
            category: String,
            hash: String,
            identifier: String,
            slotDirectory: URL,
            persistSidecar: Bool,
        ) {
            cache.withLock { $0.mirrorIdBySlotKey["\(category)/\(hash)"] = identifier }
            guard persistSidecar else { return }
            do {
                try FileManager.default.createDirectory(at: slotDirectory, withIntermediateDirectories: true)
                let sidecarURL = slotDirectory.appendingPathComponent(SharedFiles.mirrorIdentifierFileName, isDirectory: false)
                try Data(identifier.utf8).write(to: sidecarURL, options: .atomic)
            } catch {
                Self.logger.error("[FPMap] failed to write mirror id sidecar: \(FilesErrorCause(error).text, privacy: .public)")
            }
        }

        private func mirrorSlotRoot(for url: URL) -> (slotDir: URL, rootItemURL: URL)? {
            let mirrorComponents = SharedFilesFolder.normalizedComponents(of: config.mirrorRootURL)
            let targetComponents = SharedFilesFolder.normalizedComponents(of: url)
            guard targetComponents.count >= mirrorComponents.count + 3,
                  Array(targetComponents.prefix(mirrorComponents.count)) == mirrorComponents
            else {
                return nil
            }
            let category = targetComponents[mirrorComponents.count]
            let hash = targetComponents[mirrorComponents.count + 1]
            let leaf = targetComponents[mirrorComponents.count + 2]
            guard !Self.isMirrorMetadataSidecarName(leaf) else { return nil }
            let slotDir = config.mirrorRootURL
                .appendingPathComponent(category, isDirectory: true)
                .appendingPathComponent(hash, isDirectory: true)
            return (slotDir, slotDir.appendingPathComponent(leaf))
        }

        private func parseMirrorSlot(for url: URL) -> (category: String, hash: String)? {
            let mirrorComponents = SharedFilesFolder.normalizedComponents(of: config.mirrorRootURL)
            let targetComponents = SharedFilesFolder.normalizedComponents(of: url)
            guard targetComponents.count >= mirrorComponents.count + 3,
                  Array(targetComponents.prefix(mirrorComponents.count)) == mirrorComponents
            else {
                return nil
            }
            let leaf = targetComponents[mirrorComponents.count + 2]
            guard !Self.isMirrorMetadataSidecarName(leaf) else { return nil }
            let category = targetComponents[mirrorComponents.count]
            let hash = targetComponents[mirrorComponents.count + 1]
            return (category, hash)
        }

        private func recoverIdentifierByHash(category: String, hash: String) -> MappedItemID? {
            switch category {
            case "vroot":
                for kind in MappedRootKind.allCases where Self.sha256Hex(kind.rawValue) == hash {
                    return .virtualRoot(kind)
                }
                return nil
            case "conv", "convdir", "convfold", "convfile", "convuser":
                let area = resolveActiveArea()
                guard let convRoot = area.conversationsURL else { return nil }
                return DataAreaItems.withoutMaterializing {
                    var queue: [String?] = [nil]
                    while !queue.isEmpty {
                        let parentRel = queue.removeFirst()
                        let dirURL = parentRel.map { convRoot.appendingPathComponent($0, isDirectory: true) } ?? convRoot
                        for item in DataAreaItems.list(in: dirURL) {
                            let childRel = parentRel.map { "\($0)/\(item.name)" } ?? item.name
                            if item.url.pathExtension.lowercased() == ConversationFileFormat.packageExtension {
                                if category == "convuser" {
                                    guard item.status == .downloaded else { continue }
                                    let filesRoot = ConversationPackage.filesURL(package: item.url)
                                    var subQueue: [String?] = [nil]
                                    while !subQueue.isEmpty {
                                        let subParent = subQueue.removeFirst()
                                        let subDirURL = subParent.map { filesRoot.appendingPathComponent($0, isDirectory: true) } ?? filesRoot
                                        for userItem in DataAreaItems.list(in: subDirURL) {
                                            let subpath = subParent.map { "\($0)/\(userItem.name)" } ?? userItem.name
                                            if Self.sha256Hex("\(childRel)/\(subpath)") == hash {
                                                return .conversationUserFile(package: childRel, subpath: subpath)
                                            }
                                            if userItem.isDirectory, userItem.status == .downloaded {
                                                subQueue.append(subpath)
                                            }
                                        }
                                    }
                                } else if category != "convdir", Self.sha256Hex(childRel) == hash {
                                    return category == "conv" ? .conversationPackage(childRel) : .conversationFolder(childRel)
                                }
                            } else if item.isDirectory {
                                if category == "convdir", Self.sha256Hex(childRel) == hash {
                                    return .conversationDir(childRel)
                                }
                                queue.append(childRel)
                            }
                        }
                    }
                    return nil
                }
            case "cmodel":
                let area = resolveActiveArea()
                guard let modelsURL = area.modelsURL else { return nil }
                return DataAreaItems.withoutMaterializing {
                    for item in DataAreaItems.list(in: modelsURL) where !item.isDirectory {
                        guard SmallFileKind.model.parseFileName(item.name) != nil else { continue }
                        if Self.sha256Hex(item.name) == hash {
                            return .cloudModel(item.name)
                        }
                    }
                    return nil
                }
            case "smodel":
                let area = resolveActiveArea()
                guard let managedModelsURL = area.managedModelsURL else { return nil }
                return DataAreaItems.withoutMaterializing {
                    for item in DataAreaItems.list(in: managedModelsURL) where !item.isDirectory {
                        guard SmallFileKind.managedModel.parseFileName(item.name) != nil else { continue }
                        if Self.sha256Hex(item.name) == hash {
                            return .subscriptionModel(item.name)
                        }
                    }
                    return nil
                }
            case "lmodel":
                var queue: [String?] = [nil]
                while !queue.isEmpty {
                    let parentRel = queue.removeFirst()
                    let dirURL = parentRel.map { config.localModelsURL.appendingPathComponent($0, isDirectory: true) } ?? config.localModelsURL
                    let names = (try? FileManager.default.contentsOfDirectory(atPath: dirURL.path)) ?? []
                    for name in names where !name.hasPrefix(".") {
                        let childRel = parentRel.map { "\($0)/\(name)" } ?? name
                        if Self.sha256Hex(childRel) == hash {
                            return .localModel(childRel)
                        }
                        if LocalModel.isPackageName(name) { continue }
                        var isDir: ObjCBool = false
                        if FileManager.default.fileExists(atPath: dirURL.appendingPathComponent(name).path, isDirectory: &isDir), isDir.boolValue {
                            queue.append(childRel)
                        }
                    }
                }
                return nil
            default:
                return nil
            }
        }

        // MARK: Placeholder & Materialization (startProvidingItem / stopProvidingItem)

        func preparePlaceholderDirectory(at mirrorURL: URL, identifier: NSFileProviderItemIdentifier) throws {
            let parentDir = mirrorURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
            if let (category, hash) = parseMirrorSlot(for: mirrorURL) {
                var identifier = identifier.rawValue
                if case let .conversationFile(rel, _) = MappedItemID.parse(raw: identifier) { identifier = MappedItemID.conversationFolder(rel).rawIdentifier }
                rememberMirrorSlot(
                    category: category,
                    hash: hash,
                    identifier: identifier,
                    slotDirectory: parentDir,
                    persistSidecar: true,
                )
            }
        }

        func startProvidingItem(at url: URL) throws {
            try inSlot(of: url) { try provideItem(at: url) }
        }

        /// One at a time for each file handed out: a file opened again while it is being saved must not take the place of the
        /// newer one.
        private func inSlot<Value>(of url: URL, _ work: () throws -> Value) rethrows -> Value {
            guard let lock = slotLock(of: url) else { return try work() }
            return try lock.withLock(work)
        }

        private func slotLock(of url: URL) -> NSLock? {
            guard let slot = parseMirrorSlot(for: url) else { return nil }
            return cache.withLock { state in
                let lock = state.slotLocks["\(slot.category)/\(slot.hash)"] ?? NSLock()
                state.slotLocks["\(slot.category)/\(slot.hash)"] = lock
                return lock
            }
        }

        /// Files finds the app for a tapped file by what is at its address, and shows an empty preview instead of the conversation
        /// when nothing is there yet. An empty package is enough: what is in it comes once it is read (`startProvidingItem`).
        func holdPlace(of identifier: NSFileProviderItemIdentifier, at url: URL) {
            guard case .conversationPackage = MappedItemID.parse(identifier), !FileManager.default.fileExists(atPath: url.path),
                  // Taken: the package itself is being put there.
                  let lock = slotLock(of: url), lock.try()
            else { return }
            defer { lock.unlock() }
            do {
                try preparePlaceholderDirectory(at: url, identifier: identifier)
                if !FileManager.default.fileExists(atPath: url.path) { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false) }
            } catch { Self.logger.error("[FPMap] no place for a conversation: \(FilesErrorCause(error).text, privacy: .public)") }
        }

        private func provideItem(at url: URL) throws {
            // Local shared files are already on disk directly.
            if sharedFolder.identifier(for: url) != nil {
                guard FileManager.default.fileExists(atPath: url.path) else {
                    throw SharedFilesError.noSuchItem(url.path)
                }
                return
            }

            guard let itemIdentifier = persistentIdentifierForItem(at: url),
                  let id = MappedItemID.parse(itemIdentifier)
            else {
                throw SharedFilesError.noSuchItem(url.path)
            }

            try preparePlaceholderDirectory(at: url, identifier: itemIdentifier)

            switch id {
            case .local:
                guard FileManager.default.fileExists(atPath: url.path) else {
                    throw SharedFilesError.noSuchItem(url.path)
                }
            case .virtualRoot, .conversationDir:
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            case let .conversationPackage(rel):
                try materializeConversation(relativePath: rel, to: url)
            case let .conversationFolder(rel):
                try materializeConversationFolder(rel, to: url)
            case let .conversationFile(rel, name):
                try materializeConversationFile(rel, name: name, to: url)
            case let .conversationUserFile(package, subpath):
                try materializeConversationUserFile(packageRel: package, subpath: subpath, to: url)
            case let .cloudModel(fileName):
                try materializeCloudModel(fileName: fileName, to: url)
            case let .subscriptionModel(fileName):
                try materializeSubscriptionModel(fileName: fileName, to: url)
            case let .localModel(rel):
                try materializeLocalModel(relativePath: rel, to: url)
            }
        }

        /// Removes ONLY cached copies inside `.fp-mirror/`. Never touches real user files or data areas.
        func stopProvidingItem(at url: URL) {
            let mirrorComponents = SharedFilesFolder.normalizedComponents(of: config.mirrorRootURL)
            let targetComponents = SharedFilesFolder.normalizedComponents(of: url)
            guard targetComponents.count > mirrorComponents.count,
                  Array(targetComponents.prefix(mirrorComponents.count)) == mirrorComponents
            else {
                return
            }
            let fm = FileManager.default
            try? fm.removeItem(at: url)
            let slotDir = url.deletingLastPathComponent()
            try? fm.removeItem(at: slotDir.appendingPathComponent(Self.mirrorStampSidecarName, isDirectory: false))
        }

        // MARK: In-Place Edit Write-Back (itemChanged)

        /// `itemChanged(at:)` for Files, which takes no error: a change that is not saved is logged, marked on the item and
        /// kept aside, and the item's real contents are what is opened next. Returns what Files has to look at again.
        func saveChange(at url: URL) -> [NSFileProviderItemIdentifier] {
            let id = persistentIdentifierForItem(at: url).flatMap(MappedItemID.parse)
            return inSlot(of: url) {
                do {
                    let changed = try itemChanged(at: url)
                    if id == nil, changed.isEmpty { Self.logger.error("[FPMap] a change to an unknown item was not saved") }
                    if let id { try unsaved.set(nil, for: id.rawIdentifier) }
                    return changed
                } catch {
                    let atMs = ConversationTimestamp.milliseconds(of: config.now())
                    let secretStripping: FilesUnsavedFolder.SecretStrippingMode
                    let isModel: Bool
                    switch id {
                    case .cloudModel:
                        secretStripping = .model
                        isModel = true
                    case .subscriptionModel:
                        secretStripping = .subscriptionModel
                        isModel = true
                    default:
                        secretStripping = .none
                        isModel = false
                    }
                    let reason = Self.unsavedReason(error, isModel: isModel, atMs: atMs)
                    Self.logger.error("[FPMap] a change was not saved: \(reason.kind.rawValue, privacy: .public) \(reason.domain, privacy: .public) \(reason.code)")
                    guard let id else { return [] }
                    let slotInfo = mirrorSlotRoot(for: url)
                    let keepTarget: URL = if case .conversationUserFile = id { slotInfo?.rootItemURL ?? url } else { url }
                    let stampDir = slotInfo?.slotDir ?? url.deletingLastPathComponent()
                    do {
                        try unsaved.keep(keepTarget, atMs: atMs, secretStripping: secretStripping)
                    } catch { Self.logger.error("[FPMap] what was not saved cannot be kept: \(FilesErrorCause(error).text, privacy: .public)") }
                    do { try unsaved.set(reason, for: id.rawIdentifier) } catch {
                        Self.logger.error("[FPMap] cannot mark an item as not saved: \(FilesErrorCause(error).text, privacy: .public)")
                    }
                    if case .cloudModel = id { Self.removeKey(fromMirror: url) }
                    if case .subscriptionModel = id { Self.removeSubscriptionCredentials(fromMirror: url) }
                    try? FileManager.default.removeItem(at: stampDir.appendingPathComponent(Self.mirrorStampSidecarName, isDirectory: false))
                    return [id.parent.itemIdentifier, id.itemIdentifier]
                }
            }
        }

        private static func unsavedReason(_ error: Error, isModel: Bool, atMs: Int64) -> FilesUnsavedReason {
            let cause = FilesErrorCause(error)
            let kind: FilesUnsavedReason.Kind = switch error {
            case MappedFileProviderError.invalidDocument where isModel: .modelFormat
            case MappedFileProviderError.plaintextSecretsRejected: .containsKey
            case MappedFileProviderError.invalidDocument, is ConversationMerge.MergeError: .damaged
            default: .failed
            }
            return FilesUnsavedReason(kind: kind, domain: cause.domain, code: cause.code, atMs: atMs)
        }

        /// A refused model stays where other apps read it until it is opened again, so the key goes at once: out of the file,
        /// or with the file when it cannot be told where the key is.
        private static func removeKey(fromMirror url: URL) {
            guard let data = try? Data(contentsOf: url), let clean = FilesModelFile.withoutKey(data) else {
                try? FileManager.default.removeItem(at: url)
                return
            }
            guard clean != data else { return }
            do { try clean.write(to: url, options: .atomic) } catch { try? FileManager.default.removeItem(at: url) }
        }

        private static func removeSubscriptionCredentials(fromMirror url: URL) {
            guard let data = try? Data(contentsOf: url), FilesManagedModelFile.withoutCredentials(data) != nil else {
                try? FileManager.default.removeItem(at: url)
                return
            }
        }

        private func withUnsavedReasons(_ entries: [MappedFileProviderEntry]) -> [MappedFileProviderEntry] {
            let reasons = unsaved.all(nowMs: ConversationTimestamp.milliseconds(of: config.now()))
            guard !reasons.isEmpty else { return entries }
            let text = self.text()
            return entries.map { entry in
                var entry = entry
                entry.unsavedReason = reasons[entry.identifier]?.sentence(text)
                return entry
            }
        }

        @discardableResult
        func itemChanged(at url: URL) throws -> [NSFileProviderItemIdentifier] {
            if let localPath = sharedFolder.identifier(for: url) {
                postDarwinDidChangeNotification()
                return [SharedFilesIdentifiers.itemIdentifier(for: SharedFilesFolder.parentIdentifier(of: localPath))]
            }

            guard let itemIdentifier = persistentIdentifierForItem(at: url),
                  let id = MappedItemID.parse(itemIdentifier)
            else {
                return []
            }

            switch id {
            case .local, .virtualRoot, .conversationDir:
                return []
            case let .conversationPackage(rel):
                try writeBackConversationChange(relativePath: rel, mirrorURL: url)
                postDarwinDidChangeNotification()
                return [id.parent.itemIdentifier, id.itemIdentifier]
            case let .conversationFile(rel, name):
                // Only to be looked at. What an app writes here all the same is kept aside (`saveChange`).
                if let file = try? conversationFile(rel, name: name, area: resolveActiveArea()), FileManager.default.contentsEqual(atPath: url.path, andPath: file.url.path) { return [] }
                throw MappedFileProviderError.protectedItem(id.rawIdentifier)
            case let .conversationFolder(rel):
                let slot = mirrorSlotDirectory(category: "convfold", key: rel)
                guard SharedFilesFolder.normalizedComponents(of: url).count > SharedFilesFolder.normalizedComponents(of: slot).count + 1 else { return [] }
                // Made again when it is opened next.
                try? FileManager.default.removeItem(at: slot.appendingPathComponent(Self.mirrorStampSidecarName, isDirectory: false))
                throw MappedFileProviderError.protectedItem(id.rawIdentifier)
            case let .conversationUserFile(package, subpath):
                guard try writeBackConversationUserFileChange(packageRel: package, subpath: subpath, mirrorURL: url) else {
                    return []
                }
                postDarwinDidChangeNotification()
                return [
                    id.parent.itemIdentifier,
                    id.itemIdentifier,
                    MappedItemID.conversationFolder(package).itemIdentifier,
                    MappedItemID.conversationPackage(package).itemIdentifier,
                ]
            case let .cloudModel(fileName):
                try writeBackCloudModelChange(fileName: fileName, mirrorURL: url)
                postDarwinDidChangeNotification()
                return [MappedRootKind.cloudModels.itemIdentifier, id.itemIdentifier]
            case let .subscriptionModel(fileName):
                try writeBackSubscriptionModelChange(fileName: fileName, mirrorURL: url)
                postDarwinDidChangeNotification()
                return [MappedRootKind.subscriptionModels.itemIdentifier, id.itemIdentifier]
            case let .localModel(rel) where LocalModel.isPackageName(rel):
                // The settings in it may be newer than the copy that was handed out. Opened again, it is the real one.
                Self.logger.error("[FPMap] a change to a local model package was not saved: it can only be read")
                return [id.itemIdentifier]
            case let .localModel(rel):
                try writeBackLocalModelChange(relativePath: rel, mirrorURL: url)
                postDarwinDidChangeNotification()
                return [id.parent.itemIdentifier, id.itemIdentifier]
            }
        }

        // MARK: Mutations (Import, Create Directory, Rename, Reparent, Delete, Trash)

        func importDocument(
            at fileURL: URL,
            toParentItemIdentifier parentIdentifier: NSFileProviderItemIdentifier,
        ) throws -> (entry: MappedFileProviderEntry, changedContainers: [NSFileProviderItemIdentifier]) {
            guard let parentID = MappedItemID.parse(parentIdentifier) else {
                throw SharedFilesError.noSuchItem(parentIdentifier.rawValue)
            }
            let accessing = fileURL.startAccessingSecurityScopedResource()
            defer { if accessing { fileURL.stopAccessingSecurityScopedResource() } }

            switch parentID {
            case let .local(parentPath):
                if parentPath == SharedFilesFolder.rootIdentifier {
                    try ensureNoVirtualRootCollision(named: fileURL.lastPathComponent)
                }
                let imported = try sharedFolder.importItem(at: fileURL, into: parentPath)
                postDarwinDidChangeNotification()
                return (MappedFileProviderEntry(sharedEntry: imported), [parentIdentifier])

            case .virtualRoot(.conversations), .conversationDir:
                let (entry, changed) = try importConversation(from: fileURL)
                postDarwinDidChangeNotification()
                return (entry, changed)

            case .virtualRoot(.cloudModels):
                let entry = try importCloudModel(from: fileURL)
                postDarwinDidChangeNotification()
                return (entry, [MappedRootKind.cloudModels.itemIdentifier])

            case .virtualRoot(.subscriptionModels):
                let entry = try importSubscriptionModel(from: fileURL)
                postDarwinDidChangeNotification()
                return (entry, [MappedRootKind.subscriptionModels.itemIdentifier])

            case .virtualRoot(.localModels):
                let entry = try importLocalModel(from: fileURL, into: nil)
                postDarwinDidChangeNotification()
                return (entry, [MappedRootKind.localModels.itemIdentifier])

            case let .localModel(parentRel):
                let entry = try importLocalModel(from: fileURL, into: parentRel)
                postDarwinDidChangeNotification()
                return (entry, [parentIdentifier])

            case let .conversationFolder(rel):
                let entry = try importConversationUserItem(from: fileURL, packageRel: rel, intoSubpath: nil, preferredName: nil)
                postDarwinDidChangeNotification()
                return (
                    entry,
                    [
                        parentIdentifier,
                        MappedItemID.conversationFolder(rel).itemIdentifier,
                        MappedItemID.conversationPackage(rel).itemIdentifier,
                    ],
                )

            case let .conversationUserFile(package, parentSubpath):
                let entry = try importConversationUserItem(from: fileURL, packageRel: package, intoSubpath: parentSubpath, preferredName: nil)
                postDarwinDidChangeNotification()
                return (
                    entry,
                    [
                        parentIdentifier,
                        MappedItemID.conversationFolder(package).itemIdentifier,
                        MappedItemID.conversationPackage(package).itemIdentifier,
                    ],
                )

            case .conversationPackage, .conversationFile, .cloudModel, .subscriptionModel:
                throw SharedFilesError.notADirectory(parentIdentifier.rawValue)
            }
        }

        func createDirectory(
            withName directoryName: String,
            inParentItemIdentifier parentIdentifier: NSFileProviderItemIdentifier,
        ) throws -> (entry: MappedFileProviderEntry, changedContainers: [NSFileProviderItemIdentifier]) {
            guard let parentID = MappedItemID.parse(parentIdentifier) else {
                throw SharedFilesError.noSuchItem(parentIdentifier.rawValue)
            }
            switch parentID {
            case let .local(parentPath):
                if parentPath == SharedFilesFolder.rootIdentifier {
                    try ensureNoVirtualRootCollision(named: directoryName)
                }
                let created = try sharedFolder.createDirectory(named: directoryName, in: parentPath)
                postDarwinDidChangeNotification()
                return (MappedFileProviderEntry(sharedEntry: created), [parentIdentifier])

            case .virtualRoot(.localModels):
                let entry = try createLocalModelDirectory(named: directoryName, in: nil)
                postDarwinDidChangeNotification()
                return (entry, [MappedRootKind.localModels.itemIdentifier])

            case let .localModel(parentRel):
                let entry = try createLocalModelDirectory(named: directoryName, in: parentRel)
                postDarwinDidChangeNotification()
                return (entry, [parentIdentifier])

            case .virtualRoot(.conversations), .virtualRoot(.cloudModels), .virtualRoot(.subscriptionModels), .conversationDir:
                throw MappedFileProviderError.unsupportedOperation("Cannot create custom directories inside \(parentID.rawIdentifier)")

            case let .conversationFolder(rel):
                let entry = try createConversationUserDirectory(named: directoryName, packageRel: rel, inSubpath: nil)
                postDarwinDidChangeNotification()
                return (
                    entry,
                    [
                        parentIdentifier,
                        MappedItemID.conversationFolder(rel).itemIdentifier,
                        MappedItemID.conversationPackage(rel).itemIdentifier,
                    ],
                )

            case let .conversationUserFile(package, parentSubpath):
                let entry = try createConversationUserDirectory(named: directoryName, packageRel: package, inSubpath: parentSubpath)
                postDarwinDidChangeNotification()
                return (
                    entry,
                    [
                        parentIdentifier,
                        MappedItemID.conversationFolder(package).itemIdentifier,
                        MappedItemID.conversationPackage(package).itemIdentifier,
                    ],
                )

            case .conversationPackage, .conversationFile, .cloudModel, .subscriptionModel:
                throw SharedFilesError.notADirectory(parentIdentifier.rawValue)
            }
        }

        func renameItem(
            withIdentifier itemIdentifier: NSFileProviderItemIdentifier,
            toName itemName: String,
        ) throws -> (entry: MappedFileProviderEntry, changedContainers: [NSFileProviderItemIdentifier]) {
            guard let id = MappedItemID.parse(itemIdentifier) else {
                throw SharedFilesError.noSuchItem(itemIdentifier.rawValue)
            }
            switch id {
            case let .local(path):
                guard path != SharedFilesFolder.rootIdentifier else {
                    throw MappedFileProviderError.protectedItem(path)
                }
                let parentPath = SharedFilesFolder.parentIdentifier(of: path)
                if parentPath == SharedFilesFolder.rootIdentifier {
                    try ensureNoVirtualRootCollision(named: itemName)
                }
                let renamed = try sharedFolder.rename(path, to: itemName)
                removeSharedPlaceholder(for: path)
                postDarwinDidChangeNotification()
                return (
                    MappedFileProviderEntry(sharedEntry: renamed),
                    [SharedFilesIdentifiers.itemIdentifier(for: parentPath)],
                )

            case .virtualRoot, .conversationDir, .conversationFolder, .conversationFile:
                throw MappedFileProviderError.protectedItem(id.rawIdentifier)

            case let .conversationPackage(rel):
                let updated = try renameConversation(relativePath: rel, toName: itemName)
                postDarwinDidChangeNotification()
                return (updated, [id.parent.itemIdentifier, id.itemIdentifier])

            case let .conversationUserFile(package, subpath):
                let updated = try moveConversationUserFile(
                    packageRel: package,
                    fromSubpath: subpath,
                    toParentSubpath: parentRelativePath(of: subpath),
                    newName: itemName,
                )
                postDarwinDidChangeNotification()
                return (
                    updated,
                    [
                        id.parent.itemIdentifier,
                        MappedItemID.conversationFolder(package).itemIdentifier,
                        MappedItemID.conversationPackage(package).itemIdentifier,
                    ],
                )

            case let .cloudModel(fileName):
                let updated = try renameCloudModel(fileName: fileName, toName: itemName)
                postDarwinDidChangeNotification()
                return (updated, [MappedRootKind.cloudModels.itemIdentifier, id.itemIdentifier])

            case .subscriptionModel:
                throw MappedFileProviderError.unsupportedOperation("Subscription model files cannot be renamed")

            case let .localModel(rel):
                let updated = try moveLocalModel(relativePath: rel, toParent: parentRelativePath(of: rel), newName: itemName)
                postDarwinDidChangeNotification()
                return (updated, [id.parent.itemIdentifier])
            }
        }

        func reparentItem(
            withIdentifier itemIdentifier: NSFileProviderItemIdentifier,
            toParentItemWithIdentifier parentIdentifier: NSFileProviderItemIdentifier,
            newName: String?,
        ) throws -> (entry: MappedFileProviderEntry, changedContainers: [NSFileProviderItemIdentifier]) {
            guard let id = MappedItemID.parse(itemIdentifier),
                  let parentID = MappedItemID.parse(parentIdentifier)
            else {
                throw SharedFilesError.noSuchItem(itemIdentifier.rawValue)
            }
            switch (id, parentID) {
            case let (.local(path), .local(parentPath)):
                guard path != SharedFilesFolder.rootIdentifier else {
                    throw MappedFileProviderError.protectedItem(path)
                }
                let targetName = newName ?? ((path as NSString).lastPathComponent)
                if parentPath == SharedFilesFolder.rootIdentifier {
                    try ensureNoVirtualRootCollision(named: targetName)
                }
                let oldParent = SharedFilesFolder.parentIdentifier(of: path)
                let moved = try sharedFolder.move(path, to: parentPath, newName: newName)
                removeSharedPlaceholder(for: path)
                postDarwinDidChangeNotification()
                return (
                    MappedFileProviderEntry(sharedEntry: moved),
                    [SharedFilesIdentifiers.itemIdentifier(for: oldParent), parentIdentifier],
                )

            case let (.local(path), .conversationFolder(destRel)):
                let moved = try reparentLocalItemIntoConversation(localPath: path, destPackageRel: destRel, destSubpath: nil, newName: newName)
                postDarwinDidChangeNotification()
                let oldParent = SharedFilesIdentifiers.itemIdentifier(for: SharedFilesFolder.parentIdentifier(of: path))
                return (
                    moved,
                    [
                        oldParent,
                        parentIdentifier,
                        MappedItemID.conversationFolder(destRel).itemIdentifier,
                        MappedItemID.conversationPackage(destRel).itemIdentifier,
                    ],
                )

            case let (.local(path), .conversationUserFile(destRel, destSubpath)):
                let moved = try reparentLocalItemIntoConversation(localPath: path, destPackageRel: destRel, destSubpath: destSubpath, newName: newName)
                postDarwinDidChangeNotification()
                let oldParent = SharedFilesIdentifiers.itemIdentifier(for: SharedFilesFolder.parentIdentifier(of: path))
                return (
                    moved,
                    [
                        oldParent,
                        parentIdentifier,
                        MappedItemID.conversationFolder(destRel).itemIdentifier,
                        MappedItemID.conversationPackage(destRel).itemIdentifier,
                    ],
                )

            case let (.conversationUserFile(srcRel, srcSubpath), .conversationFolder(destRel)) where srcRel == destRel:
                let moved = try moveConversationUserFile(packageRel: srcRel, fromSubpath: srcSubpath, toParentSubpath: nil, newName: newName)
                postDarwinDidChangeNotification()
                return (
                    moved,
                    [
                        id.parent.itemIdentifier,
                        parentIdentifier,
                        MappedItemID.conversationFolder(srcRel).itemIdentifier,
                        MappedItemID.conversationPackage(srcRel).itemIdentifier,
                    ],
                )

            case let (.conversationUserFile(srcRel, srcSubpath), .conversationUserFile(destRel, destSubpath)) where srcRel == destRel:
                let moved = try moveConversationUserFile(packageRel: srcRel, fromSubpath: srcSubpath, toParentSubpath: destSubpath, newName: newName)
                postDarwinDidChangeNotification()
                return (
                    moved,
                    [
                        id.parent.itemIdentifier,
                        parentIdentifier,
                        MappedItemID.conversationFolder(srcRel).itemIdentifier,
                        MappedItemID.conversationPackage(srcRel).itemIdentifier,
                    ],
                )

            case let (.conversationUserFile(srcRel, srcSubpath), .conversationFolder(destRel)):
                let moved = try reparentConversationUserFileAcrossConversations(
                    fromPackageRel: srcRel,
                    subpath: srcSubpath,
                    toPackageRel: destRel,
                    destSubpath: nil,
                    newName: newName,
                )
                postDarwinDidChangeNotification()
                return (
                    moved,
                    [
                        id.parent.itemIdentifier,
                        parentIdentifier,
                        MappedItemID.conversationFolder(srcRel).itemIdentifier,
                        MappedItemID.conversationPackage(srcRel).itemIdentifier,
                        MappedItemID.conversationFolder(destRel).itemIdentifier,
                        MappedItemID.conversationPackage(destRel).itemIdentifier,
                    ],
                )

            case let (.conversationUserFile(srcRel, srcSubpath), .conversationUserFile(destRel, destSubpath)):
                let moved = try reparentConversationUserFileAcrossConversations(
                    fromPackageRel: srcRel,
                    subpath: srcSubpath,
                    toPackageRel: destRel,
                    destSubpath: destSubpath,
                    newName: newName,
                )
                postDarwinDidChangeNotification()
                return (
                    moved,
                    [
                        id.parent.itemIdentifier,
                        parentIdentifier,
                        MappedItemID.conversationFolder(srcRel).itemIdentifier,
                        MappedItemID.conversationPackage(srcRel).itemIdentifier,
                        MappedItemID.conversationFolder(destRel).itemIdentifier,
                        MappedItemID.conversationPackage(destRel).itemIdentifier,
                    ],
                )

            case let (.conversationUserFile(srcRel, srcSubpath), .local(destLocalParent)):
                let moved = try reparentConversationUserFileToLocal(
                    fromPackageRel: srcRel,
                    subpath: srcSubpath,
                    toLocalParent: destLocalParent,
                    newName: newName,
                )
                postDarwinDidChangeNotification()
                return (
                    moved,
                    [
                        id.parent.itemIdentifier,
                        parentIdentifier,
                        MappedItemID.conversationFolder(srcRel).itemIdentifier,
                        MappedItemID.conversationPackage(srcRel).itemIdentifier,
                    ],
                )

            case let (.localModel(rel), .virtualRoot(.localModels)):
                let moved = try moveLocalModel(relativePath: rel, toParent: nil, newName: newName)
                postDarwinDidChangeNotification()
                return (moved, [id.parent.itemIdentifier, MappedRootKind.localModels.itemIdentifier])

            case let (.localModel(rel), .localModel(parentRel)):
                let moved = try moveLocalModel(relativePath: rel, toParent: parentRel, newName: newName)
                postDarwinDidChangeNotification()
                return (moved, [id.parent.itemIdentifier, parentIdentifier])

            case (.virtualRoot, _), (.conversationDir, _), (.conversationFolder, _), (.conversationFile, _):
                throw MappedFileProviderError.protectedItem(id.rawIdentifier)

            default:
                throw MappedFileProviderError.unsupportedOperation("Reparenting from \(id.rawIdentifier) to \(parentID.rawIdentifier) is not supported")
            }
        }

        func deleteItem(withIdentifier itemIdentifier: NSFileProviderItemIdentifier) throws -> [NSFileProviderItemIdentifier] {
            guard let id = MappedItemID.parse(itemIdentifier) else {
                throw SharedFilesError.noSuchItem(itemIdentifier.rawValue)
            }
            switch id {
            case let .local(path):
                guard path != SharedFilesFolder.rootIdentifier else {
                    throw MappedFileProviderError.protectedItem(path)
                }
                try sharedFolder.delete(path)
                removeSharedPlaceholder(for: path)
                postDarwinDidChangeNotification()
                return [SharedFilesIdentifiers.itemIdentifier(for: SharedFilesFolder.parentIdentifier(of: path))]

            case .virtualRoot, .conversationDir, .conversationFolder, .conversationFile:
                throw MappedFileProviderError.protectedItem(id.rawIdentifier)

            case let .conversationPackage(rel):
                try deleteConversation(relativePath: rel)
                postDarwinDidChangeNotification()
                return [id.parent.itemIdentifier, MappedRootKind.conversations.itemIdentifier]

            case let .conversationUserFile(package, subpath):
                try deleteConversationUserFile(packageRel: package, subpath: subpath)
                postDarwinDidChangeNotification()
                return [
                    id.parent.itemIdentifier,
                    MappedItemID.conversationFolder(package).itemIdentifier,
                    MappedItemID.conversationPackage(package).itemIdentifier,
                ]

            case let .cloudModel(fileName):
                try deleteCloudModel(fileName: fileName)
                postDarwinDidChangeNotification()
                return [MappedRootKind.cloudModels.itemIdentifier]

            case let .subscriptionModel(fileName):
                try deleteSubscriptionModel(fileName: fileName)
                postDarwinDidChangeNotification()
                return [MappedRootKind.subscriptionModels.itemIdentifier]

            case let .localModel(rel):
                try deleteLocalModel(relativePath: rel)
                postDarwinDidChangeNotification()
                return [id.parent.itemIdentifier]
            }
        }

        /// Trashing delegates directly to marker-first permanent deletion (matching FlowDown's cross-device delete semantics).
        func trashItem(withIdentifier itemIdentifier: NSFileProviderItemIdentifier) throws -> (entry: MappedFileProviderEntry?, changedContainers: [NSFileProviderItemIdentifier]) {
            let existing = try? entry(for: itemIdentifier)
            let changed = try deleteItem(withIdentifier: itemIdentifier)
            return (existing, changed)
        }

        // MARK: - Conversations Implementation

        private func readTitleBridge() -> TitleBridgeFile? {
            guard let stamp = Self.stamp(config.titlesFileURL) else { return nil }
            if let known = cache.withLock({ $0.titles }), known.stamp == stamp { return known.file }
            guard let data = try? Data(contentsOf: config.titlesFileURL) else { return nil }
            let file = try? JSONDecoder().decode(TitleBridgeFile.self, from: data)
            cache.withLock { $0.titles = (stamp, file) }
            return file
        }

        /// Changes whenever the file does. Nil when it is not there.
        private static func stamp(_ url: URL) -> String? {
            var info = stat()
            guard stat(url.path, &info) == 0 else { return nil }
            return "\(info.st_ino)|\(info.st_size)|\(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec)"
        }

        private func updateTitleBridge(_ mutate: (inout [String: TitleBridgeEntry]) -> Void) {
            let url = config.titlesFileURL
            guard FileManager.default.fileExists(atPath: url.path) else { return }
            do {
                try DataAreaFiles.writing(url, options: .forReplacing) { actual in
                    var file: TitleBridgeFile
                    if let data = try? Data(contentsOf: actual),
                       let decoded = try? JSONDecoder().decode(TitleBridgeFile.self, from: data)
                    {
                        file = decoded
                    } else {
                        file = TitleBridgeFile(version: 1, updatedAtMs: ConversationTimestamp.milliseconds(of: config.now()), entries: [:])
                    }
                    mutate(&file.entries)
                    file.updatedAtMs = ConversationTimestamp.milliseconds(of: config.now())
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
                    let encoded = try encoder.encode(file)
                    try DataAreaFiles.replaceItem(at: actual, with: encoded)
                }
            } catch {
                Self.logger.error("[FPMap] failed updating titles.json cache: \(FilesErrorCause(error).text, privacy: .public)")
            }
        }

        /// The day or month a folder in the copy is named after. The folder's own times are those of the copy.
        private static func date(ofFolder path: String) -> Date? {
            let parts = (path as NSString).lastPathComponent.split(separator: "-").compactMap { Int($0) }
            guard parts.count == 2 || parts.count == 3 else { return nil }
            return DateComponents(
                calendar: Calendar(identifier: .gregorian), year: parts[0], month: parts[1], day: parts.count == 3 ? parts[2] : 1,
            ).date
        }

        /// Nil when the folder cannot be listed.
        private func countConversationFolderChildren(at dirURL: URL, relativeFolder: String?, area: ResolvedDataArea) -> Int? {
            DataAreaItems.withoutMaterializing {
                guard let items = try? items(in: dirURL) else { return nil }
                let deleted = waitingChanges(in: area, kind: .conversation).deleted
                var count = 0
                for item in items {
                    if item.url.pathExtension.lowercased() == ConversationFileFormat.packageExtension {
                        guard !deleted.contains(relativeFolder.map { "\($0)/\(item.name)" } ?? item.name) else { continue }
                        if item.status == .notDownloaded || DataAreaItems.status(of: ConversationPackage.jsonlURL(package: item.url)) != .missing {
                            // The package and its folder.
                            count += 2
                        }
                    } else if item.isDirectory {
                        count += 1
                    }
                }
                return count
            }
        }

        private struct ConversationScanMeta {
            var id: String?
            var title: String?
            var creationMs: Int64?
            var modifiedMs: Int64?
        }

        private func listConversationDirectory(
            at dirURL: URL,
            relativeFolder: String?,
            area: ResolvedDataArea,
        ) throws -> [MappedFileProviderEntry] {
            try DataAreaItems.withoutMaterializing {
                let parentId = relativeFolder.map { MappedItemID.conversationDir($0).rawIdentifier }
                    ?? MappedRootKind.conversations.rawValue
                var listed: ListedNames?
                defer { remember(listed, inside: parentId) }
                // Each before it is read, so that a change while it is read shows later.
                var stamps = [dirURL.path: Self.stamp(dirURL) ?? "", config.titlesFileURL.path: Self.stamp(config.titlesFileURL) ?? ""]
                let items = try items(in: dirURL)
                guard !items.isEmpty else { return [] }

                let titlesFile = readTitleBridge()
                let titles = titlesFile?.entries ?? [:]
                // Whether the stamps tell of every change to the names.
                var isTraceable = titlesFile != nil || stamps[config.titlesFileURL.path] == ""
                let waiting = waitingChanges(in: area, kind: .conversation)

                var dirEntries: [MappedFileProviderEntry] = []
                struct PkgCandidate {
                    let relPath: String
                    let url: URL
                    let isDownloaded: Bool
                    let isUnreadable: Bool
                    let title: String
                    let fallbackStem: String
                    let shortId: String
                    let size: Int64
                    let creationDate: Date?
                    let modificationDate: Date?
                }
                var pkgCandidates: [PkgCandidate] = []

                for item in items {
                    let childRel = relativeFolder.map { "\($0)/\(item.name)" } ?? item.name
                    if item.url.pathExtension.lowercased() == ConversationFileFormat.packageExtension {
                        let jsonlURL = ConversationPackage.jsonlURL(package: item.url)
                        let effectiveStatus: DataAreaItemStatus = if item.status == .notDownloaded || item.isPlaceholder {
                            .notDownloaded
                        } else {
                            DataAreaItems.status(of: jsonlURL)
                        }
                        if effectiveStatus != .downloaded, !item.isPlaceholder { isTraceable = false }
                        if effectiveStatus == .missing {
                            continue
                        }
                        guard !waiting.deleted.contains(childRel) else { continue }
                        let isLocallyDownloaded = (effectiveStatus == .downloaded)
                        // Could not be copied, which opening it tells. Not something iCloud still has to bring.
                        let isUnreadable = area.copy?.unreadableConversations[childRel] != nil
                        let bridge = titles[childRel]

                        var resolvedId = bridge?.id.lowercased()
                        // It is here now, so it says its title itself.
                        var resolvedTitle = isLocallyDownloaded && bridge?.isDate == true ? nil : bridge?.title
                        // A name can have no ":", and this has to look like the time FlowDown shows.
                        if bridge?.isDate == true { resolvedTitle = resolvedTitle?.replacingOccurrences(of: ":", with: "\u{2236}") }
                        var creationMs = bridge?.creationMs
                        var modifiedMs = bridge?.modifiedMs

                        if isLocallyDownloaded, (resolvedTitle == nil || resolvedTitle?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true || resolvedId == nil) {
                            stamps[jsonlURL.path] = Self.stamp(jsonlURL) ?? ""
                            let scanned = lightweightScanConversationJSONL(at: jsonlURL)
                            // It may only be unreadable for now.
                            if scanned.id == nil { isTraceable = false }
                            if resolvedId == nil { resolvedId = scanned.id }
                            if resolvedTitle == nil || resolvedTitle?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true {
                                resolvedTitle = scanned.title
                            }
                            if creationMs == nil { creationMs = scanned.creationMs }
                            if modifiedMs == nil { modifiedMs = scanned.modifiedMs }
                        }

                        let fallbackStem = item.url.deletingPathExtension().lastPathComponent
                        let shortId = resolvedId.map { ConversationPackage.shortId($0) }
                            ?? String(Self.sha256Hex(childRel).prefix(8))

                        // Without all its attachments a conversation is not whole, and is not handed out as if it were.
                        var isWhole = true
                        let resourceSize: Int64
                        let jsonlMtime: Date?
                        let resourceCreation: Date?
                        if isLocallyDownloaded {
                            (resourceSize, isWhole) = packageDiskSizeWithoutMaterializing(packageURL: item.url)
                            let jVals = try? jsonlURL.resourceValues(forKeys: [.contentModificationDateKey, .creationDateKey])
                            jsonlMtime = jVals?.contentModificationDate
                            resourceCreation = jVals?.creationDate
                        } else {
                            resourceSize = 0
                            jsonlMtime = nil
                            resourceCreation = nil
                        }

                        let finalCreationMs = creationMs ?? ConversationPackage.creationMilliseconds(fromRelativePath: childRel)
                        let creationDate = finalCreationMs.map { Date(timeIntervalSince1970: TimeInterval($0) / 1000.0) } ?? resourceCreation
                        let bridgeModDate = modifiedMs.map { Date(timeIntervalSince1970: TimeInterval($0) / 1000.0) }
                        let modificationDate: Date? = switch (bridgeModDate, jsonlMtime) {
                        case let (a?, b?): max(a, b)
                        case let (a?, nil): a
                        case let (nil, b?): b
                        case (nil, nil): creationDate
                        }

                        pkgCandidates.append(PkgCandidate(
                            relPath: childRel,
                            url: item.url,
                            isDownloaded: isLocallyDownloaded && isWhole || isUnreadable,
                            isUnreadable: isUnreadable,
                            title: waiting.names[childRel] ?? resolvedTitle ?? "",
                            fallbackStem: fallbackStem,
                            shortId: shortId,
                            size: resourceSize,
                            creationDate: creationDate,
                            modificationDate: modificationDate,
                        ))
                    } else if item.isDirectory {
                        let values = try? item.url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
                        dirEntries.append(MappedFileProviderEntry(
                            identifier: MappedItemID.conversationDir(childRel).rawIdentifier,
                            parentIdentifier: parentId,
                            name: item.name,
                            isDirectory: true,
                            typeIdentifier: UTType.folder.identifier,
                            size: 0,
                            creationDate: area.copy == nil ? values?.creationDate : Self.date(ofFolder: childRel),
                            modificationDate: area.copy == nil ? values?.contentModificationDate : Self.date(ofFolder: childRel),
                            childCount: countConversationFolderChildren(at: item.url, relativeFolder: childRel, area: area),
                            isDownloaded: nil,
                            isDownloading: nil,
                            capabilities: [.allowsContentEnumerating, .allowsAddingSubItems],
                        ))
                    }
                }

                let displayNames = MappedFilenameSanitizer.assignDisplayNames(
                    items: pkgCandidates.map { (key: $0.relPath, title: $0.title, fallbackStem: $0.fallbackStem, shortId: $0.shortId) },
                    fileExtension: ConversationFileFormat.packageExtension,
                )
                let folderNames = MappedFilenameSanitizer.folderNames(besides: displayNames, others: dirEntries.map(\.name))
                if isTraceable {
                    let names = folderNames.reduce(into: displayNames) { $0[MappedItemID.conversationFolder($1.key).rawIdentifier] = $1.value }
                    listed = ListedNames(root: area.root, copy: area.copy, waiting: waiting, stamps: stamps, names: names)
                }

                let pkgEntries: [MappedFileProviderEntry] = pkgCandidates.map { pkg in
                    let name = displayNames[pkg.relPath] ?? "\(pkg.fallbackStem).\(ConversationFileFormat.packageExtension)"
                    let isDownloadedFlag: Bool? = area.isUbiquitous ? pkg.isDownloaded : nil
                    let isDownloadingFlag: Bool? = area.isUbiquitous ? false : nil
                    return MappedFileProviderEntry(
                        identifier: MappedItemID.conversationPackage(pkg.relPath).rawIdentifier,
                        parentIdentifier: parentId,
                        name: name,
                        isDirectory: false,
                        typeIdentifier: MappedFileProviderContract.conversationUTTypeIdentifier,
                        size: pkg.size,
                        creationDate: pkg.creationDate,
                        modificationDate: pkg.modificationDate,
                        childCount: nil,
                        isDownloaded: isDownloadedFlag,
                        isDownloading: isDownloadingFlag,
                        capabilities: pkg.isUnreadable ? [.allowsReading, .allowsDeleting] : [.allowsReading, .allowsWriting, .allowsRenaming, .allowsDeleting],
                    )
                }

                // Nothing is read for them: how many files are in one is told once it is opened.
                let folderEntries = pkgCandidates.map { pkg in
                    MappedFileProviderEntry(
                        identifier: MappedItemID.conversationFolder(pkg.relPath).rawIdentifier,
                        parentIdentifier: parentId,
                        name: folderNames[pkg.relPath] ?? pkg.fallbackStem,
                        isDirectory: true,
                        typeIdentifier: UTType.folder.identifier,
                        size: 0,
                        creationDate: pkg.creationDate,
                        modificationDate: pkg.modificationDate,
                        childCount: nil,
                        capabilities: [.allowsContentEnumerating, .allowsAddingSubItems],
                    )
                }

                return dirEntries + withUnsavedReasons(pkgEntries + folderEntries)
            }
        }

        // MARK: A Conversation's Folder

        /// What a conversation's folder shows: `conversation.jsonl`, virtual message attachments (skipping any whose full
        /// original lives in `files/`), and all real top-level files and folders inside `<package>/files/`.
        private func conversationFolderEntries(_ rel: String, area: ResolvedDataArea) throws -> [MappedFileProviderEntry] {
            let packageURL = try requireConversation(rel, in: area)
            let (virtualEntries, userEntries) = try DataAreaItems.withoutMaterializing { () throws -> ([MappedFileProviderEntry], [MappedFileProviderEntry]) in
                let realItems = try topLevelConversationUserItems(in: packageURL, rel: rel, area: area)
                let reserved = Set(realItems.map { $0.name.lowercased() })
                let virtualFiles = try conversationFiles(rel, of: packageURL, reserved: reserved)
                let virtual = virtualFiles.compactMap { makeVirtualConversationFileEntry(rel: rel, file: $0, area: area) }
                let real = realItems.map { makeConversationUserFileEntry(packageRel: rel, subpath: $0.name, item: $0, area: area) }
                return (virtual, real)
            }
            return withUnsavedReasons(virtualEntries + userEntries)
        }

        private func conversationFolderVirtualEntries(_ rel: String, area: ResolvedDataArea, only name: String) throws -> [MappedFileProviderEntry] {
            let packageURL = try requireConversation(rel, in: area)
            let entries = try DataAreaItems.withoutMaterializing { () throws -> [MappedFileProviderEntry] in
                let realItems = try topLevelConversationUserItems(in: packageURL, rel: rel, area: area)
                let reserved = Set(realItems.map { $0.name.lowercased() })
                return try conversationFiles(rel, of: packageURL, reserved: reserved)
                    .filter { $0.name == name }
                    .compactMap { makeVirtualConversationFileEntry(rel: rel, file: $0, area: area) }
            }
            return withUnsavedReasons(entries)
        }

        private func makeVirtualConversationFileEntry(rel: String, file: ConversationFolderFile, area: ResolvedDataArea) -> MappedFileProviderEntry? {
            let status = DataAreaItems.status(of: file.url)
            // One of iCloud's is still to come. One of this device's own that is not there never will.
            if status == .missing, !area.isUbiquitous { return nil }
            let values = status == .downloaded ? try? file.url.resourceValues(forKeys: [.fileSizeKey, .creationDateKey, .contentModificationDateKey]) : nil
            let made = file.reference?.timestampMs.map { Date(timeIntervalSince1970: TimeInterval($0) / 1000) }
            let isPlain = file.reference == nil || file.url.pathExtension == ConversationAttachmentFile.text.fileExtension
            let type = UTType(filenameExtension: (file.name as NSString).pathExtension)
            return MappedFileProviderEntry(
                identifier: MappedItemID.conversationFile(rel, name: file.name).rawIdentifier,
                parentIdentifier: MappedItemID.conversationFolder(rel).rawIdentifier,
                name: file.name,
                isDirectory: false,
                typeIdentifier: (isPlain && type?.conforms(to: .text) != true ? .plainText : type ?? .data).identifier,
                size: values?.fileSize.map(Int64.init) ?? file.reference?.bytes ?? 0,
                creationDate: made ?? values?.creationDate,
                modificationDate: made ?? values?.contentModificationDate,
                childCount: nil,
                isDownloaded: area.isUbiquitous ? status == .downloaded : nil,
                isDownloading: area.isUbiquitous ? false : nil,
                capabilities: .allowsReading,
            )
        }

        private func topLevelConversationUserItems(in packageURL: URL, rel: String, area: ResolvedDataArea) throws -> [DataAreaItem] {
            let filesDir = ConversationPackage.filesURL(package: packageURL)
            switch DataAreaItems.status(of: filesDir) {
            case .missing:
                return []
            case .notDownloaded:
                if area.isUbiquitous { throw notDownloaded(filesDir, conversation: rel) }
                return []
            case .downloaded:
                return try items(in: filesDir).filter {
                    ConversationPackage.normalizedConversationFileRelativePath($0.name) != nil
                }
            }
        }

        private func makeConversationUserFileEntry(
            packageRel: String,
            subpath: String,
            item: DataAreaItem,
            area: ResolvedDataArea,
        ) -> MappedFileProviderEntry {
            let id = MappedItemID.conversationUserFile(package: packageRel, subpath: subpath)
            if item.status == .notDownloaded {
                let type = UTType(filenameExtension: (item.name as NSString).pathExtension) ?? .data
                return MappedFileProviderEntry(
                    identifier: id.rawIdentifier,
                    parentIdentifier: id.parent.rawIdentifier,
                    name: item.name,
                    isDirectory: false,
                    typeIdentifier: type.identifier,
                    size: 0,
                    creationDate: nil,
                    modificationDate: nil,
                    childCount: nil,
                    isDownloaded: area.isUbiquitous ? false : nil,
                    isDownloading: area.isUbiquitous ? false : nil,
                    capabilities: [.allowsReading, .allowsWriting, .allowsRenaming, .allowsReparenting, .allowsDeleting],
                )
            }
            let values = try? item.url.resourceValues(forKeys: SharedFilesFolder.resourceKeys)
            let isPackage = values?.isPackage ?? false
            let isDirectory = (values?.isDirectory ?? item.isDirectory) && !isPackage
            let type: UTType = isDirectory ? .folder : (values?.contentType ?? UTType(filenameExtension: item.url.pathExtension) ?? .data)
            let childCount: Int? = if isDirectory {
                DataAreaItems.list(in: item.url).count { child in
                    ConversationPackage.normalizedConversationFileRelativePath("\(subpath)/\(child.name)") != nil
                }
            } else {
                nil
            }
            let size: Int64 = if isDirectory {
                0
            } else if isPackage {
                Self.directoryDiskSize(at: item.url)
            } else {
                Int64(values?.totalFileSize ?? values?.fileSize ?? 0)
            }
            let capabilities: NSFileProviderItemCapabilities = isDirectory
                ? [.allowsContentEnumerating, .allowsAddingSubItems, .allowsRenaming, .allowsReparenting, .allowsDeleting]
                : [.allowsReading, .allowsWriting, .allowsRenaming, .allowsReparenting, .allowsDeleting]
            return MappedFileProviderEntry(
                identifier: id.rawIdentifier,
                parentIdentifier: id.parent.rawIdentifier,
                name: item.name,
                isDirectory: isDirectory,
                typeIdentifier: type.identifier,
                size: size,
                creationDate: values?.creationDate,
                modificationDate: values?.contentModificationDate,
                childCount: childCount,
                isDownloaded: isDirectory ? nil : (area.isUbiquitous ? true : nil),
                isDownloading: isDirectory ? nil : (area.isUbiquitous ? false : nil),
                capabilities: capabilities,
            )
        }

        private static func directoryDiskSize(at url: URL) -> Int64 {
            var total: Int64 = 0
            let fm = FileManager.default
            guard let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) else { return 0 }
            for case let fileURL as URL in enumerator {
                let vals = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
                if vals?.isRegularFile == true, let sz = vals?.fileSize { total += Int64(sz) }
            }
            return total
        }

        private func conversationUserFileEntry(packageRel: String, subpath: String, area: ResolvedDataArea) throws -> MappedFileProviderEntry {
            let packageURL = try requireConversation(packageRel, in: area)
            let id = MappedItemID.conversationUserFile(package: packageRel, subpath: subpath)
            guard let url = ConversationPackage.conversationFileURL(package: packageURL, relativePath: subpath) else {
                throw SharedFilesError.noSuchItem(id.rawIdentifier)
            }
            let entry = try DataAreaItems.withoutMaterializing { () throws -> MappedFileProviderEntry in
                let status = DataAreaItems.status(of: url)
                switch status {
                case .missing:
                    throw SharedFilesError.noSuchItem(id.rawIdentifier)
                case .notDownloaded:
                    let item = DataAreaItem(url: url, isDirectory: false, status: .notDownloaded, isPlaceholder: !FileManager.default.fileExists(atPath: url.path))
                    return makeConversationUserFileEntry(packageRel: packageRel, subpath: subpath, item: item, area: area)
                case .downloaded:
                    var isDir: ObjCBool = false
                    guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else {
                        throw SharedFilesError.noSuchItem(id.rawIdentifier)
                    }
                    let item = DataAreaItem(url: url, isDirectory: isDir.boolValue, status: .downloaded, isPlaceholder: false)
                    return makeConversationUserFileEntry(packageRel: packageRel, subpath: subpath, item: item, area: area)
                }
            }
            return withUnsavedReasons([entry])[0]
        }

        private func listConversationUserDirectory(packageRel: String, subpath: String, area: ResolvedDataArea) throws -> [MappedFileProviderEntry] {
            let packageURL = try requireConversation(packageRel, in: area)
            let id = MappedItemID.conversationUserFile(package: packageRel, subpath: subpath)
            guard let dirURL = ConversationPackage.conversationFileURL(package: packageURL, relativePath: subpath) else {
                throw SharedFilesError.noSuchItem(id.rawIdentifier)
            }
            let entries = try DataAreaItems.withoutMaterializing { () throws -> [MappedFileProviderEntry] in
                let status = DataAreaItems.status(of: dirURL)
                switch status {
                case .missing:
                    throw SharedFilesError.noSuchItem(id.rawIdentifier)
                case .notDownloaded:
                    throw notDownloaded(dirURL, conversation: packageRel)
                case .downloaded:
                    let vals = try? dirURL.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
                    guard vals?.isDirectory == true, vals?.isPackage != true else {
                        throw SharedFilesError.notADirectory(id.rawIdentifier)
                    }
                    return try items(in: dirURL).compactMap { child in
                        let childSubpath = "\(subpath)/\(child.name)"
                        guard ConversationPackage.normalizedConversationFileRelativePath(childSubpath) != nil else {
                            return nil
                        }
                        return makeConversationUserFileEntry(packageRel: packageRel, subpath: childSubpath, item: child, area: area)
                    }
                }
            }
            return withUnsavedReasons(entries)
        }

        private struct ConversationFolderFile {
            let name: String
            let url: URL
            /// Nil for `conversation.jsonl`.
            let reference: ConversationAttachmentReference?
        }

        private func conversationFiles(_ rel: String, of package: URL, reserved: Set<String> = []) throws -> [ConversationFolderFile] {
            let jsonlURL = ConversationPackage.jsonlURL(package: package)
            let stamp = Self.stamp(jsonlURL)
            var references = cache.withLock { state in state.contents[jsonlURL.path].flatMap { $0.stamp == stamp ? $0.references : nil } }
            if references == nil {
                let data: Data
                do { data = try Data(contentsOf: jsonlURL, options: .mappedIfSafe) } catch {
                    switch DataAreaItems.status(of: jsonlURL) {
                    case .missing: throw SharedFilesError.noSuchItem(package.lastPathComponent)
                    case .notDownloaded: throw notDownloaded(package, conversation: rel)
                    case .downloaded: throw MappedFileProviderError.unavailable(.dataUnreadable(FilesErrorCause(error)))
                    }
                }
                // Skip large text attachments whose full original lives in `files/` so they never appear twice in `<title>`.
                let parsed = ConversationAttachmentReference.all(in: data).filter { $0.conversationFile == nil }
                references = parsed
                if let stamp {
                    cache.withLock { state in
                        if state.contents.count >= 20 { state.contents = [:] }
                        state.contents[jsonlURL.path] = (stamp, parsed)
                    }
                }
            }
            let refs = references ?? []
            let names = MappedFilenameSanitizer.fileNames(of: refs, reserved: reserved)
            return [ConversationFolderFile(name: ConversationFileFormat.jsonlFileName, url: jsonlURL, reference: nil)]
                + zip(names, refs).map { name, ref in
                    ConversationFolderFile(name: name, url: ConversationPackage.attachmentURL(package: package, fileName: ref.file), reference: ref)
                }
        }

        private func conversationFile(_ rel: String, name: String, area: ResolvedDataArea) throws -> ConversationFolderFile {
            let packageURL = try requireConversation(rel, in: area)
            let reserved = try DataAreaItems.withoutMaterializing {
                Set(try topLevelConversationUserItems(in: packageURL, rel: rel, area: area).map { $0.name.lowercased() })
            }
            guard let file = try conversationFiles(rel, of: packageURL, reserved: reserved).first(where: { $0.name == name }) else {
                throw SharedFilesError.noSuchItem(MappedItemID.conversationFile(rel, name: name).rawIdentifier)
            }
            return file
        }

        private func materializeConversationFile(_ rel: String, name: String, to mirrorURL: URL) throws {
            let area = resolveActiveArea()
            let file = try conversationFile(rel, name: name, area: area)
            try requireDownloaded(file, of: rel, in: area)
            // A copy has the time of what it was made from.
            if let known = Self.sizeAndTime(mirrorURL), known == Self.sizeAndTime(file.url) { return }
            try copyIntoMirror(mirrorURL) { staging in
                try DataAreaFiles.reading(file.url) { try FileManager.default.copyItem(at: $0, to: staging) }
            }
        }

        private func materializeConversationUserFile(packageRel: String, subpath: String, to mirrorURL: URL) throws {
            let area = resolveActiveArea()
            let packageURL = try requireConversation(packageRel, in: area)
            let id = MappedItemID.conversationUserFile(package: packageRel, subpath: subpath)
            guard let realURL = ConversationPackage.conversationFileURL(package: packageURL, relativePath: subpath) else {
                throw SharedFilesError.noSuchItem(id.rawIdentifier)
            }
            let stamp = try DataAreaItems.withoutMaterializing { () throws -> String in
                switch DataAreaItems.status(of: realURL) {
                case .missing:
                    throw SharedFilesError.noSuchItem(id.rawIdentifier)
                case .notDownloaded:
                    throw notDownloaded(realURL, conversation: packageRel)
                case .downloaded:
                    break
                }
                if let missing = Self.firstUndownloadedDescendant(in: realURL) {
                    throw notDownloaded(missing, conversation: packageRel)
                }
                return Self.recursiveStamp(of: realURL)
            }
            let stampURL = mirrorURL.deletingLastPathComponent().appendingPathComponent(Self.mirrorStampSidecarName, isDirectory: false)
            if FileManager.default.fileExists(atPath: mirrorURL.path),
               (try? String(contentsOf: stampURL, encoding: .utf8)) == stamp
            {
                return
            }
            try copyIntoMirror(mirrorURL) { staging in
                try DataAreaFiles.reading(realURL) { coordinatedSource in
                    try ConversationPackage.copyTreeStreaming(from: coordinatedSource, to: staging)
                }
            }
            try? Data(stamp.utf8).write(to: stampURL, options: .atomic)
        }

        /// The whole folder (including `conversation.jsonl`, virtual attachments, and recursive `files/`), for an app that
        /// copies it.
        private func materializeConversationFolder(_ rel: String, to mirrorURL: URL) throws {
            let area = resolveActiveArea()
            let package = try requireConversation(rel, in: area)
            let (files, userStamp) = try DataAreaItems.withoutMaterializing { () throws -> ([ConversationFolderFile], String) in
                let realItems = try topLevelConversationUserItems(in: package, rel: rel, area: area)
                let filesDir = ConversationPackage.filesURL(package: package)
                if DataAreaItems.status(of: filesDir) == .downloaded,
                   let missing = Self.firstUndownloadedDescendant(in: filesDir)
                {
                    throw notDownloaded(missing, conversation: rel)
                }
                let reserved = Set(realItems.map { $0.name.lowercased() })
                let virtual = try conversationFiles(rel, of: package, reserved: reserved)
                    .filter { area.isUbiquitous || DataAreaItems.status(of: $0.url) != .missing }
                for file in virtual { try requireDownloaded(file, of: rel, in: area) }
                let userStamp = DataAreaItems.status(of: filesDir) == .downloaded ? Self.recursiveStamp(of: filesDir) : ""
                return (virtual, userStamp)
            }
            let stamp = Self.sha256Hex(
                files.map { "\($0.name)|\(Self.sizeAndTime($0.url) ?? "")" }.joined(separator: "\n") + "\n---\n" + userStamp,
            )
            let stampURL = mirrorURL.deletingLastPathComponent().appendingPathComponent(Self.mirrorStampSidecarName, isDirectory: false)
            if FileManager.default.fileExists(atPath: mirrorURL.path), (try? String(contentsOf: stampURL, encoding: .utf8)) == stamp { return }
            try copyIntoMirror(mirrorURL) { staging in
                try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
                try DataAreaFiles.reading(package) { package in
                    for file in files {
                        let source = file.reference.map { ConversationPackage.attachmentURL(package: package, fileName: $0.file) } ?? ConversationPackage.jsonlURL(package: package)
                        try FilesCopy.clone(source, to: staging.appendingPathComponent(file.name, isDirectory: false))
                    }
                    let filesDir = ConversationPackage.filesURL(package: package)
                    if DataAreaItems.status(of: filesDir) == .downloaded {
                        for item in DataAreaItems.list(in: filesDir) where ConversationPackage.normalizedConversationFileRelativePath(item.name) != nil {
                            try ConversationPackage.copyTreeStreaming(
                                from: item.url,
                                to: staging.appendingPathComponent(item.name, isDirectory: item.isDirectory),
                            )
                        }
                    }
                }
            }
            try? Data(stamp.utf8).write(to: stampURL, options: .atomic)
        }

        private static func firstUndownloadedDescendant(in url: URL) -> URL? {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else { return nil }
            for item in DataAreaItems.list(in: url) {
                if item.status == .notDownloaded { return item.url }
                if item.isDirectory, let nested = firstUndownloadedDescendant(in: item.url) { return nested }
            }
            return nil
        }

        private static func recursiveStamp(of url: URL) -> String {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { return "" }
            if !isDir.boolValue { return sizeAndTime(url) ?? "" }
            var lines: [String] = []
            func walk(_ dir: URL, prefix: String) {
                for item in DataAreaItems.list(in: dir) {
                    let rel = prefix.isEmpty ? item.name : "\(prefix)/\(item.name)"
                    if item.status == .notDownloaded {
                        lines.append("\(rel)|nd")
                    } else if item.isDirectory {
                        lines.append("\(rel)|d")
                        walk(item.url, prefix: rel)
                    } else {
                        lines.append("\(rel)|f|\(sizeAndTime(item.url) ?? "")")
                    }
                }
            }
            walk(url, prefix: "")
            lines.sort()
            return sha256Hex(lines.joined(separator: "\n"))
        }

        // MARK: Writable Conversation `files/` Operations

        private func requireDownloadedConversationPackage(_ rel: String, in area: ResolvedDataArea) throws -> URL {
            let packageURL = try requireConversation(rel, in: area, orNotDownloaded: false)
            if area.isUbiquitous, DataAreaItems.withoutMaterializing({ DataAreaItems.status(of: ConversationPackage.jsonlURL(package: packageURL)) }) == .notDownloaded {
                throw notDownloaded(packageURL, conversation: rel)
            }
            let filesDir = ConversationPackage.filesURL(package: packageURL)
            if area.isUbiquitous, DataAreaItems.withoutMaterializing({ DataAreaItems.status(of: filesDir) }) == .notDownloaded {
                throw notDownloaded(filesDir, conversation: rel)
            }
            return packageURL
        }

        private func requireConversationUserParentDir(packageRel: String, packageURL: URL, parentSubpath: String?) throws -> URL {
            guard let parentSubpath else {
                return ConversationPackage.filesURL(package: packageURL)
            }
            let parentID = MappedItemID.conversationUserFile(package: packageRel, subpath: parentSubpath)
            guard let parentURL = ConversationPackage.conversationFileURL(package: packageURL, relativePath: parentSubpath) else {
                throw SharedFilesError.noSuchItem(parentID.rawIdentifier)
            }
            return try DataAreaItems.withoutMaterializing {
                switch DataAreaItems.status(of: parentURL) {
                case .missing:
                    throw SharedFilesError.noSuchItem(parentID.rawIdentifier)
                case .notDownloaded:
                    throw notDownloaded(parentURL, conversation: packageRel)
                case .downloaded:
                    let vals = try? parentURL.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
                    guard vals?.isDirectory == true, vals?.isPackage != true else {
                        throw SharedFilesError.notADirectory(parentID.rawIdentifier)
                    }
                    return parentURL
                }
            }
        }

        private static func isValidConversationUserLeafName(_ name: String) -> Bool {
            guard SharedFilesFolder.isValidName(name), !name.hasPrefix("."), !name.contains("\\") else { return false }
            return !name.unicodeScalars.contains(where: ConversationPackage.isForbiddenControlScalar)
        }

        private func validateConversationUserDestination(
            name: String,
            packageRel: String,
            packageURL: URL,
            parentSubpath: String?,
            excludingSubpath: String?,
            area: ResolvedDataArea,
        ) throws -> (subpath: String, url: URL) {
            guard Self.isValidConversationUserLeafName(name) else {
                throw SharedFilesError.invalidName(name)
            }
            if parentSubpath == nil {
                if name.caseInsensitiveCompare(ConversationFileFormat.jsonlFileName) == .orderedSame {
                    throw MappedFileProviderError.protectedItem(
                        MappedItemID.conversationFile(packageRel, name: ConversationFileFormat.jsonlFileName).rawIdentifier,
                    )
                }
                let reserved = try DataAreaItems.withoutMaterializing {
                    Set(try topLevelConversationUserItems(in: packageURL, rel: packageRel, area: area).map { $0.name.lowercased() })
                }
                let virtualFiles = try conversationFiles(packageRel, of: packageURL, reserved: reserved)
                if let clash = virtualFiles.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
                    throw MappedFileProviderError.protectedItem(
                        MappedItemID.conversationFile(packageRel, name: clash.name).rawIdentifier,
                    )
                }
            }
            let targetSubpath = parentSubpath.map { "\($0)/\(name)" } ?? name
            guard ConversationPackage.normalizedConversationFileRelativePath(targetSubpath) == targetSubpath,
                  let targetURL = ConversationPackage.conversationFileURL(package: packageURL, relativePath: targetSubpath)
            else {
                throw SharedFilesError.invalidName(name)
            }
            let parentURL = try requireConversationUserParentDir(packageRel: packageRel, packageURL: packageURL, parentSubpath: parentSubpath)
            let siblings = DataAreaItems.withoutMaterializing { DataAreaItems.list(in: parentURL) }
            if let clash = siblings.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
                let clashSubpath = parentSubpath.map { "\($0)/\(clash.name)" } ?? clash.name
                if clashSubpath != excludingSubpath {
                    throw SharedFilesError.collision(
                        existing: MappedItemID.conversationUserFile(package: packageRel, subpath: clashSubpath).rawIdentifier,
                    )
                }
            }
            return (targetSubpath, targetURL)
        }

        private static func containsNonRegularOrDirectory(at url: URL) throws -> Bool {
            let fm = FileManager.default
            let rootType = try fm.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType
            guard rootType == .typeRegular || rootType == .typeDirectory else { return true }
            guard rootType == .typeDirectory else { return false }
            let subpaths = fm.enumerator(atPath: url.path)?.compactMap { $0 as? String } ?? []
            for sub in subpaths {
                let type = try fm.attributesOfItem(atPath: url.appendingPathComponent(sub).path)[.type] as? FileAttributeType
                if type != .typeRegular && type != .typeDirectory { return true }
            }
            return false
        }

        private func importConversationUserItem(
            from sourceURL: URL,
            packageRel: String,
            intoSubpath parentSubpath: String?,
            preferredName: String?,
        ) throws -> MappedFileProviderEntry {
            let area = resolveActiveArea()
            let packageURL = try requireDownloadedConversationPackage(packageRel, in: area)
            let name = preferredName ?? sourceURL.lastPathComponent
            let dest = try validateConversationUserDestination(
                name: name,
                packageRel: packageRel,
                packageURL: packageURL,
                parentSubpath: parentSubpath,
                excludingSubpath: nil,
                area: area,
            )
            var isDirFlag: ObjCBool = false
            guard FileManager.default.fileExists(atPath: sourceURL.path, isDirectory: &isDirFlag) else {
                throw SharedFilesError.noSuchItem(sourceURL.lastPathComponent)
            }
            let isDirectory = isDirFlag.boolValue
            let nowMs = ConversationTimestamp.milliseconds(of: config.now())

            if let areaId = area.copy?.areaId {
                let outline = conversationOutline(of: packageURL)
                let request = FilesRequest(
                    areaId: areaId,
                    createdMs: nowMs,
                    action: .writeConversationFile,
                    path: packageRel,
                    conversationId: knownConversationId(outline, packageRel),
                    subpath: dest.subpath,
                    payloadIsDirectory: isDirectory,
                )
                try change(
                    request,
                    payload: { payloadURL in
                        try DataAreaFiles.reading(sourceURL) { coordinatedSource in
                            if try Self.containsNonRegularOrDirectory(at: coordinatedSource) {
                                throw MappedFileProviderError.invalidDocument("conversation file contains unsupported item type")
                            }
                            try ConversationPackage.copyTreeStreaming(from: coordinatedSource, to: payloadURL)
                        }
                    },
                    inCopy: { payloadURL in
                        let fm = FileManager.default
                        let parent = dest.url.deletingLastPathComponent()
                        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
                        let stagingRoot = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: parent, create: true)
                        defer { try? fm.removeItem(at: stagingRoot) }
                        let staging = stagingRoot.appendingPathComponent(dest.url.lastPathComponent)
                        try ConversationPackage.copyTreeStreaming(from: payloadURL, to: staging)
                        try FilesCopy.swap(staging, into: dest.url)
                    },
                )
            } else {
                try DataAreaFiles.reading(sourceURL, writing: dest.url) { coordinatedSource, coordinatedDest in
                    if try Self.containsNonRegularOrDirectory(at: coordinatedSource) {
                        throw MappedFileProviderError.invalidDocument("conversation file contains unsupported item type")
                    }
                    let fm = FileManager.default
                    let parent = coordinatedDest.deletingLastPathComponent()
                    try fm.createDirectory(at: parent, withIntermediateDirectories: true)
                    let stagingRoot = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: parent, create: true)
                    defer { try? fm.removeItem(at: stagingRoot) }
                    let staging = stagingRoot.appendingPathComponent(coordinatedDest.lastPathComponent)
                    try ConversationPackage.copyTreeStreaming(from: coordinatedSource, to: staging)
                    try fm.moveItem(at: staging, to: coordinatedDest)
                }
            }

            let newID = MappedItemID.conversationUserFile(package: packageRel, subpath: dest.subpath)
            try? unsaved.set(nil, for: newID.rawIdentifier)
            return try conversationUserFileEntry(packageRel: packageRel, subpath: dest.subpath, area: area)
        }

        private func createConversationUserDirectory(
            named directoryName: String,
            packageRel: String,
            inSubpath parentSubpath: String?,
        ) throws -> MappedFileProviderEntry {
            let area = resolveActiveArea()
            let packageURL = try requireDownloadedConversationPackage(packageRel, in: area)
            let dest = try validateConversationUserDestination(
                name: directoryName,
                packageRel: packageRel,
                packageURL: packageURL,
                parentSubpath: parentSubpath,
                excludingSubpath: nil,
                area: area,
            )
            let nowMs = ConversationTimestamp.milliseconds(of: config.now())

            if let areaId = area.copy?.areaId {
                let outline = conversationOutline(of: packageURL)
                let request = FilesRequest(
                    areaId: areaId,
                    createdMs: nowMs,
                    action: .createConversationDirectory,
                    path: packageRel,
                    conversationId: knownConversationId(outline, packageRel),
                    subpath: dest.subpath,
                )
                try change(request) { _ in
                    try FileManager.default.createDirectory(at: dest.url, withIntermediateDirectories: true)
                }
            } else {
                try DataAreaFiles.writing(dest.url) { coordinatedDest in
                    try FileManager.default.createDirectory(at: coordinatedDest.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try FileManager.default.createDirectory(at: coordinatedDest, withIntermediateDirectories: false)
                }
            }

            return try conversationUserFileEntry(packageRel: packageRel, subpath: dest.subpath, area: area)
        }

        private func writeBackConversationUserFileChange(packageRel: String, subpath: String, mirrorURL: URL) throws -> Bool {
            let area = resolveActiveArea()
            let packageURL = try requireDownloadedConversationPackage(packageRel, in: area)
            let id = MappedItemID.conversationUserFile(package: packageRel, subpath: subpath)
            guard let realURL = ConversationPackage.conversationFileURL(package: packageURL, relativePath: subpath) else {
                throw SharedFilesError.noSuchItem(id.rawIdentifier)
            }
            let expectedSlotDir = mirrorSlotDirectory(category: "convuser", key: "\(packageRel)/\(subpath)")
            let slotDir: URL
            let mirrorRoot: URL
            if let slotInfo = mirrorSlotRoot(for: mirrorURL),
               SharedFilesFolder.normalizedComponents(of: slotInfo.slotDir) == SharedFilesFolder.normalizedComponents(of: expectedSlotDir)
            {
                slotDir = slotInfo.slotDir
                mirrorRoot = slotInfo.rootItemURL
            } else {
                guard !Self.isMirrorMetadataSidecarName(mirrorURL.lastPathComponent) else { return false }
                slotDir = expectedSlotDir
                mirrorRoot = mirrorURL
            }
            guard !Self.isMirrorMetadataSidecarName(mirrorRoot.lastPathComponent),
                  mirrorRoot.lastPathComponent.precomposedStringWithCanonicalMapping
                  == realURL.lastPathComponent.precomposedStringWithCanonicalMapping
            else { return false }

            let status = DataAreaItems.withoutMaterializing { DataAreaItems.status(of: realURL) }
            switch status {
            case .missing:
                throw SharedFilesError.noSuchItem(id.rawIdentifier)
            case .notDownloaded:
                throw notDownloaded(realURL, conversation: packageRel)
            case .downloaded:
                break
            }
            let fm = FileManager.default
            var realIsDirFlag: ObjCBool = false
            guard fm.fileExists(atPath: realURL.path, isDirectory: &realIsDirFlag) else {
                throw SharedFilesError.noSuchItem(id.rawIdentifier)
            }
            let realIsDir = realIsDirFlag.boolValue
            let realValues = try? realURL.resourceValues(forKeys: [.isPackageKey])
            let realIsPackage = realValues?.isPackage ?? false
            if realIsDir, !realIsPackage {
                // Non-package directories cannot be overwritten via itemChanged; child edits belong to their own items.
                throw MappedFileProviderError.invalidDocument("conversation folder cannot be overwritten directly")
            }

            if try Self.containsNonRegularOrDirectory(at: mirrorRoot) {
                throw MappedFileProviderError.invalidDocument("conversation file contains unsupported item type")
            }
            var isDirFlag: ObjCBool = false
            guard fm.fileExists(atPath: mirrorRoot.path, isDirectory: &isDirFlag) else {
                throw SharedFilesError.noSuchItem(id.rawIdentifier)
            }
            let isDirectory = isDirFlag.boolValue
            guard isDirectory == realIsDir else {
                throw MappedFileProviderError.invalidDocument("conversation file item type does not match target")
            }
            let nowMs = ConversationTimestamp.milliseconds(of: config.now())

            if let areaId = area.copy?.areaId {
                let outline = conversationOutline(of: packageURL)
                let request = FilesRequest(
                    areaId: areaId,
                    createdMs: nowMs,
                    action: .writeConversationFile,
                    path: packageRel,
                    conversationId: knownConversationId(outline, packageRel),
                    subpath: subpath,
                    payloadIsDirectory: isDirectory,
                )
                try change(
                    request,
                    payload: { payloadURL in
                        try ConversationPackage.copyTreeStreaming(from: mirrorRoot, to: payloadURL)
                    },
                    inCopy: { payloadURL in
                        let parent = realURL.deletingLastPathComponent()
                        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
                        let stagingRoot = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: parent, create: true)
                        defer { try? fm.removeItem(at: stagingRoot) }
                        let staging = stagingRoot.appendingPathComponent(realURL.lastPathComponent)
                        try ConversationPackage.copyTreeStreaming(from: payloadURL, to: staging)
                        try FilesCopy.swap(staging, into: realURL)
                    },
                )
            } else {
                try DataAreaFiles.writing(realURL, options: .forReplacing) { coordinatedTarget in
                    let parent = coordinatedTarget.deletingLastPathComponent()
                    try fm.createDirectory(at: parent, withIntermediateDirectories: true)
                    let stagingRoot = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: parent, create: true)
                    defer { try? fm.removeItem(at: stagingRoot) }
                    let staging = stagingRoot.appendingPathComponent(coordinatedTarget.lastPathComponent)
                    try ConversationPackage.copyTreeStreaming(from: mirrorRoot, to: staging)
                    try FilesCopy.swap(staging, into: coordinatedTarget)
                }
            }

            let stamp = Self.recursiveStamp(of: realURL)
            let stampURL = slotDir.appendingPathComponent(Self.mirrorStampSidecarName, isDirectory: false)
            try? Data(stamp.utf8).write(to: stampURL, options: .atomic)
            return true
        }

        private func moveConversationUserFile(
            packageRel: String,
            fromSubpath srcSubpath: String,
            toParentSubpath targetParentSubpath: String?,
            newName: String?,
        ) throws -> MappedFileProviderEntry {
            let area = resolveActiveArea()
            let packageURL = try requireDownloadedConversationPackage(packageRel, in: area)
            let srcID = MappedItemID.conversationUserFile(package: packageRel, subpath: srcSubpath)
            guard let srcURL = ConversationPackage.conversationFileURL(package: packageURL, relativePath: srcSubpath) else {
                throw SharedFilesError.noSuchItem(srcID.rawIdentifier)
            }
            try DataAreaItems.withoutMaterializing {
                switch DataAreaItems.status(of: srcURL) {
                case .missing:
                    throw SharedFilesError.noSuchItem(srcID.rawIdentifier)
                case .notDownloaded:
                    throw notDownloaded(srcURL, conversation: packageRel)
                case .downloaded:
                    break
                }
            }
            if let targetParentSubpath,
               targetParentSubpath.caseInsensitiveCompare(srcSubpath) == .orderedSame
               || targetParentSubpath.lowercased().hasPrefix(srcSubpath.lowercased() + "/")
            {
                throw SharedFilesError.invalidDestination(
                    MappedItemID.conversationUserFile(package: packageRel, subpath: targetParentSubpath).rawIdentifier,
                )
            }
            let targetName = newName ?? (srcSubpath as NSString).lastPathComponent
            let dest = try validateConversationUserDestination(
                name: targetName,
                packageRel: packageRel,
                packageURL: packageURL,
                parentSubpath: targetParentSubpath,
                excludingSubpath: srcSubpath,
                area: area,
            )
            if dest.subpath == srcSubpath {
                return try conversationUserFileEntry(packageRel: packageRel, subpath: srcSubpath, area: area)
            }

            let nowMs = ConversationTimestamp.milliseconds(of: config.now())
            let isCaseOnly = dest.subpath.caseInsensitiveCompare(srcSubpath) == .orderedSame

            if let areaId = area.copy?.areaId {
                let outline = conversationOutline(of: packageURL)
                let request = FilesRequest(
                    areaId: areaId,
                    createdMs: nowMs,
                    action: .moveConversationFile,
                    path: packageRel,
                    conversationId: knownConversationId(outline, packageRel),
                    subpath: srcSubpath,
                    destinationSubpath: dest.subpath,
                )
                try change(request) { _ in
                    let fm = FileManager.default
                    if isCaseOnly {
                        let temp = srcURL.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString)")
                        try fm.moveItem(at: srcURL, to: temp)
                        try fm.moveItem(at: temp, to: dest.url)
                    } else {
                        try fm.createDirectory(at: dest.url.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try fm.moveItem(at: srcURL, to: dest.url)
                    }
                }
            } else if isCaseOnly {
                try DataAreaFiles.writing(srcURL, options: .forMoving) { coordinatedSource in
                    let fm = FileManager.default
                    let temp = coordinatedSource.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString)")
                    let finalURL = coordinatedSource.deletingLastPathComponent().appendingPathComponent(targetName)
                    try fm.moveItem(at: coordinatedSource, to: temp)
                    try fm.moveItem(at: temp, to: finalURL)
                }
            } else {
                try DataAreaFiles.move(srcURL, to: dest.url)
            }

            removeConversationUserMirrors(forPackage: packageRel, subpathPrefix: srcSubpath)
            return try conversationUserFileEntry(packageRel: packageRel, subpath: dest.subpath, area: area)
        }

        private func deleteConversationUserFile(packageRel: String, subpath: String) throws {
            let area = resolveActiveArea()
            let packageURL = try requireDownloadedConversationPackage(packageRel, in: area)
            let id = MappedItemID.conversationUserFile(package: packageRel, subpath: subpath)
            guard let targetURL = ConversationPackage.conversationFileURL(package: packageURL, relativePath: subpath) else {
                throw SharedFilesError.noSuchItem(id.rawIdentifier)
            }
            guard DataAreaItems.withoutMaterializing({ DataAreaItems.status(of: targetURL) }) != .missing else {
                throw SharedFilesError.noSuchItem(id.rawIdentifier)
            }
            let nowMs = ConversationTimestamp.milliseconds(of: config.now())

            if let areaId = area.copy?.areaId {
                let outline = conversationOutline(of: packageURL)
                let request = FilesRequest(
                    areaId: areaId,
                    createdMs: nowMs,
                    action: .deleteConversationFile,
                    path: packageRel,
                    conversationId: knownConversationId(outline, packageRel),
                    subpath: subpath,
                )
                try change(request) { _ in
                    try Self.removeFromCopy(targetURL)
                }
            } else {
                try DataAreaFiles.remove(targetURL)
            }

            removeConversationUserMirrors(forPackage: packageRel, subpathPrefix: subpath)
        }

        private func reparentLocalItemIntoConversation(
            localPath: String,
            destPackageRel: String,
            destSubpath: String?,
            newName: String?,
        ) throws -> MappedFileProviderEntry {
            guard localPath != SharedFilesFolder.rootIdentifier else {
                throw MappedFileProviderError.protectedItem(localPath)
            }
            guard let sourceURL = sharedFolder.url(for: localPath),
                  FileManager.default.fileExists(atPath: sourceURL.path)
            else {
                throw SharedFilesError.noSuchItem(localPath)
            }
            let entry = try importConversationUserItem(
                from: sourceURL,
                packageRel: destPackageRel,
                intoSubpath: destSubpath,
                preferredName: newName ?? sourceURL.lastPathComponent,
            )
            try sharedFolder.delete(localPath)
            removeSharedPlaceholder(for: localPath)
            return entry
        }

        private func reparentConversationUserFileAcrossConversations(
            fromPackageRel srcRel: String,
            subpath srcSubpath: String,
            toPackageRel destRel: String,
            destSubpath: String?,
            newName: String?,
        ) throws -> MappedFileProviderEntry {
            let area = resolveActiveArea()
            let srcPackageURL = try requireDownloadedConversationPackage(srcRel, in: area)
            let srcID = MappedItemID.conversationUserFile(package: srcRel, subpath: srcSubpath)
            guard let srcURL = ConversationPackage.conversationFileURL(package: srcPackageURL, relativePath: srcSubpath) else {
                throw SharedFilesError.noSuchItem(srcID.rawIdentifier)
            }
            try DataAreaItems.withoutMaterializing {
                switch DataAreaItems.status(of: srcURL) {
                case .missing:
                    throw SharedFilesError.noSuchItem(srcID.rawIdentifier)
                case .notDownloaded:
                    throw notDownloaded(srcURL, conversation: srcRel)
                case .downloaded:
                    if let missing = Self.firstUndownloadedDescendant(in: srcURL) {
                        throw notDownloaded(missing, conversation: srcRel)
                    }
                }
            }
            let targetName = newName ?? (srcSubpath as NSString).lastPathComponent
            let entry = try importConversationUserItem(
                from: srcURL,
                packageRel: destRel,
                intoSubpath: destSubpath,
                preferredName: targetName,
            )
            try deleteConversationUserFile(packageRel: srcRel, subpath: srcSubpath)
            return entry
        }

        private func reparentConversationUserFileToLocal(
            fromPackageRel srcRel: String,
            subpath srcSubpath: String,
            toLocalParent parentPath: String,
            newName: String?,
        ) throws -> MappedFileProviderEntry {
            let area = resolveActiveArea()
            let srcPackageURL = try requireDownloadedConversationPackage(srcRel, in: area)
            let srcID = MappedItemID.conversationUserFile(package: srcRel, subpath: srcSubpath)
            guard let srcURL = ConversationPackage.conversationFileURL(package: srcPackageURL, relativePath: srcSubpath) else {
                throw SharedFilesError.noSuchItem(srcID.rawIdentifier)
            }
            try DataAreaItems.withoutMaterializing {
                switch DataAreaItems.status(of: srcURL) {
                case .missing:
                    throw SharedFilesError.noSuchItem(srcID.rawIdentifier)
                case .notDownloaded:
                    throw notDownloaded(srcURL, conversation: srcRel)
                case .downloaded:
                    if let missing = Self.firstUndownloadedDescendant(in: srcURL) {
                        throw notDownloaded(missing, conversation: srcRel)
                    }
                }
            }
            let targetName = newName ?? (srcSubpath as NSString).lastPathComponent
            if parentPath == SharedFilesFolder.rootIdentifier {
                try ensureNoVirtualRootCollision(named: targetName)
            }
            let destination = try sharedFolder.destinationURL(named: targetName, in: parentPath, replacing: nil)
            try DataAreaFiles.reading(srcURL, writing: destination.url) { coordinatedSource, coordinatedDest in
                let fm = FileManager.default
                let parent = coordinatedDest.deletingLastPathComponent()
                try fm.createDirectory(at: parent, withIntermediateDirectories: true)
                let stagingRoot = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: parent, create: true)
                defer { try? fm.removeItem(at: stagingRoot) }
                let staging = stagingRoot.appendingPathComponent(coordinatedDest.lastPathComponent)
                try ConversationPackage.copyTreeStreaming(from: coordinatedSource, to: staging)
                try fm.moveItem(at: staging, to: coordinatedDest)
            }
            try deleteConversationUserFile(packageRel: srcRel, subpath: srcSubpath)
            return MappedFileProviderEntry(sharedEntry: try sharedFolder.entry(for: destination.identifier))
        }

        private func removeConversationUserMirrors(forPackage packageRel: String, subpathPrefix: String? = nil) {
            let exactId: String? = subpathPrefix.map { MappedItemID.conversationUserFile(package: packageRel, subpath: $0).rawIdentifier }
            let prefixId = subpathPrefix.map { MappedItemID.conversationUserFile(package: packageRel, subpath: $0).rawIdentifier + "/" }
                ?? (MappedItemID.convUserFilePrefix + packageRel + "/")
            func matches(_ raw: String) -> Bool {
                if let exactId, raw == exactId { return true }
                return raw.hasPrefix(prefixId)
            }

            let matchedSlots: [String] = cache.withLock { state in
                var slots: [String] = []
                for (slotKey, identifier) in state.mirrorIdBySlotKey where slotKey.hasPrefix("convuser/") && matches(identifier) {
                    slots.append(slotKey)
                }
                for slotKey in slots {
                    state.mirrorIdBySlotKey.removeValue(forKey: slotKey)
                }
                return slots
            }
            let fm = FileManager.default
            for slotKey in matchedSlots {
                let parts = slotKey.split(separator: "/", maxSplits: 1)
                if parts.count == 2 {
                    let slotURL = config.mirrorRootURL
                        .appendingPathComponent(String(parts[0]), isDirectory: true)
                        .appendingPathComponent(String(parts[1]), isDirectory: true)
                    try? fm.removeItem(at: slotURL)
                }
            }
            let convuserRoot = config.mirrorRootURL.appendingPathComponent("convuser", isDirectory: true)
            for hashName in (try? fm.contentsOfDirectory(atPath: convuserRoot.path)) ?? [] {
                let slotURL = convuserRoot.appendingPathComponent(hashName, isDirectory: true)
                let sidecarURL = slotURL.appendingPathComponent(SharedFiles.mirrorIdentifierFileName, isDirectory: false)
                if let raw = try? String(contentsOf: sidecarURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
                   matches(raw)
                {
                    try? fm.removeItem(at: slotURL)
                }
            }
            if let subpathPrefix {
                removeMirrorSlot(category: "convuser", key: "\(packageRel)/\(subpathPrefix)")
            }
            try? unsaved.clear { matches($0) }
        }

        private func requireDownloaded(_ file: ConversationFolderFile, of rel: String, in area: ResolvedDataArea) throws {
            switch DataAreaItems.status(of: file.url) {
            case .downloaded: return
            case .missing where !area.isUbiquitous: throw SharedFilesError.noSuchItem(file.name)
            default: throw notDownloaded(file.url, conversation: rel)
            }
        }

        private func copyIntoMirror(_ mirrorURL: URL, _ copy: (URL) throws -> Void) throws {
            let parent = mirrorURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            let staging = parent.appendingPathComponent(".stage-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: staging) }
            try copy(staging)
            try FilesCopy.swap(staging, into: mirrorURL)
        }

        private static func sizeAndTime(_ url: URL) -> String? {
            var info = stat()
            guard stat(url.path, &info) == 0 else { return nil }
            return "\(info.st_size)|\(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec)"
        }

        private func lightweightScanConversationJSONL(at jsonlURL: URL) -> ConversationScanMeta {
            let stamp = Self.stamp(jsonlURL)
            if let stamp, let known = cache.withLock({ $0.scans[jsonlURL.path] }), known.stamp == stamp { return known.meta }
            guard DataAreaItems.status(of: jsonlURL) == .downloaded,
                  let data = try? Data(contentsOf: jsonlURL, options: .mappedIfSafe)
            else {
                return ConversationScanMeta()
            }
            let parsed = ConversationFileContents.parse(data)
            let info = ConversationInfo(contents: parsed)
            let latestLineMs = parsed.lines.compactMap(\.timestampMilliseconds).max()
            let meta = ConversationScanMeta(
                id: parsed.header?.id?.lowercased(),
                title: info.title,
                creationMs: parsed.header?.timestampMilliseconds,
                modifiedMs: latestLineMs ?? parsed.header?.timestampMilliseconds,
            )
            if let stamp {
                cache.withLock { state in
                    if state.scans.count >= 5000 { state.scans = [:] }
                    state.scans[jsonlURL.path] = (stamp, meta)
                }
            }
            return meta
        }

        private func packageDiskSizeWithoutMaterializing(packageURL: URL) -> (size: Int64, isWhole: Bool) {
            var total: Int64 = 0
            var isWhole = true
            let jsonlURL = ConversationPackage.jsonlURL(package: packageURL)
            if let v = try? jsonlURL.resourceValues(forKeys: [.fileSizeKey]), let sz = v.fileSize {
                total += Int64(sz)
            }
            let attachmentsURL = packageURL.appendingPathComponent(ConversationFileFormat.attachmentsDirectoryName, isDirectory: true)
            for item in DataAreaItems.list(in: attachmentsURL) where !item.isDirectory {
                guard item.status == .downloaded else {
                    isWhole = false
                    continue
                }
                if let v = try? item.url.resourceValues(forKeys: [.fileSizeKey]), let sz = v.fileSize {
                    total += Int64(sz)
                }
            }
            let filesURL = ConversationPackage.filesURL(package: packageURL)
            switch DataAreaItems.status(of: filesURL) {
            case .missing:
                break
            case .notDownloaded:
                isWhole = false
            case .downloaded:
                func walk(_ dir: URL) {
                    for item in DataAreaItems.list(in: dir) {
                        guard item.status == .downloaded else {
                            isWhole = false
                            continue
                        }
                        if item.isDirectory {
                            walk(item.url)
                        } else if let v = try? item.url.resourceValues(forKeys: [.fileSizeKey]), let sz = v.fileSize {
                            total += Int64(sz)
                        }
                    }
                }
                walk(filesURL)
            }
            return (total, isWhole)
        }

        /// Throws when the conversation cannot be read here: it is gone, FlowDown could not copy it, or iCloud still has it.
        private func requireConversation(_ rel: String, in area: ResolvedDataArea, orNotDownloaded: Bool = false) throws -> URL {
            let packageURL = try area.folder(DataAreaLayout.conversations).appendingPathComponent(rel, isDirectory: true)
            if let cause = area.copy?.unreadableConversations[rel] {
                throw MappedFileProviderError.unavailable(.dataUnreadable(FilesErrorCause(domain: cause.errorDomain, code: cause.errorCode)))
            }
            let status = DataAreaItems.status(of: packageURL)
            if status == .missing { throw SharedFilesError.noSuchItem(packageURL.lastPathComponent) }
            if status == .notDownloaded, area.isUbiquitous, !orNotDownloaded { throw notDownloaded(packageURL, conversation: rel) }
            return packageURL
        }

        /// FlowDown goes on with what waits for a download when it gets the notification, and asks iCloud for `conversation`, by
        /// path. This extension cannot ask for anything.
        private func notDownloaded(_ url: URL, conversation: String? = nil) -> MappedFileProviderError {
            if let conversation { FilesCopy.want(conversation: conversation, root: config.copyURL) }
            postDarwinDidChangeNotification()
            return .serverUnreachable("\(url.lastPathComponent) is not downloaded")
        }

        // MARK: Changes To The Copy

        private enum WaitingKind { case conversation, cloudModel, subscriptionModel }

        /// The changes FlowDown has not carried out yet, as Files has to show them.
        private func waitingChanges(in area: ResolvedDataArea, kind: WaitingKind) -> WaitingChanges {
            switch kind {
            case .conversation: if let known = area.waitingConversations { return known }
            case .cloudModel: if let known = area.waitingModels { return known }
            case .subscriptionModel: if let known = area.waitingSubscriptionModels { return known }
            }
            var result = WaitingChanges()
            guard let areaId = area.copy?.areaId else { return result }
            for request in config.requests.all() where request.areaId == areaId {
                switch (kind, request.action) {
                case (.conversation, .deleteConversation), (.cloudModel, .deleteModel), (.subscriptionModel, .deleteSubscriptionModel):
                    result.deleted.insert(request.path)
                case (.conversation, .importConversation), (.cloudModel, .importModel), (.subscriptionModel, .importSubscriptionModel):
                    result.deleted.remove(request.path)
                case (.conversation, .renameConversation), (.cloudModel, .renameModel):
                    result.names[request.path] = request.name
                case (.conversation, .editConversation), (.cloudModel, .editModel), (.subscriptionModel, .editSubscriptionModel):
                    result.names[request.path] = nil
                default:
                    break
                }
            }
            return result
        }

        /// Writes a change down for FlowDown, then shows it in the copy. Once it is written down the change is safe, so what
        /// goes wrong in the copy after that is only logged: FlowDown makes the item again.
        @discardableResult
        private func change(_ request: FilesRequest, payload: ((URL) throws -> Void)? = nil, inCopy apply: (URL) throws -> Void) throws -> FilesRequest {
            let written = try config.requests.add(request, payload: payload)
            do { try apply(config.requests.payloadURL(of: written)) } catch {
                Self.logger.error("[FPMap] a change is written down but not in the copy: \(FilesErrorCause(error).text, privacy: .public)")
            }
            return written
        }

        /// Runs a change of Storage's, with the errors of this store.
        private static func checked<Value>(_ work: () throws -> Value) throws -> Value {
            do { return try work() } catch let error as FilesChangeError {
                throw switch error {
                case let .invalidDocument(reason): MappedFileProviderError.invalidDocument(reason)
                case .plaintextSecrets: MappedFileProviderError.plaintextSecretsRejected
                case .modelKeepsKey: MappedFileProviderError.unavailable(.modelKeepsKey)
                case .modelDamaged: MappedFileProviderError.unavailable(.modelDamaged)
                }
            }
        }

        private func materializeConversation(relativePath rel: String, to mirrorURL: URL) throws {
            let area = resolveActiveArea()
            let realPackageURL = try requireConversation(rel, in: area)
            if area.isUbiquitous, !packageDiskSizeWithoutMaterializing(packageURL: realPackageURL).isWhole { throw notDownloaded(realPackageURL, conversation: rel) }

            let currentStamp = packageStamp(for: realPackageURL)
            let stampURL = mirrorURL.deletingLastPathComponent().appendingPathComponent(Self.mirrorStampSidecarName, isDirectory: false)
            if FileManager.default.fileExists(atPath: ConversationPackage.jsonlURL(package: mirrorURL).path),
               let existingStamp = try? String(contentsOf: stampURL, encoding: .utf8),
               existingStamp == currentStamp
            {
                return
            }

            func copy(_ coordinatedSource: URL) throws {
                let fm = FileManager.default
                let parentDir = mirrorURL.deletingLastPathComponent()
                try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)
                let staging = parentDir.appendingPathComponent(".stage-\(UUID().uuidString).fdconv", isDirectory: true)
                defer { try? fm.removeItem(at: staging) }
                try fm.copyItem(at: coordinatedSource, to: staging)
                try Self.replaceDirectoryOrFileAtomically(at: mirrorURL, with: staging)
            }
            do { try DataAreaFiles.reading(realPackageURL, copy) } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                // FlowDown put a newer one in its place just now.
                try DataAreaFiles.reading(realPackageURL, copy)
            }
            try? Data(currentStamp.utf8).write(to: stampURL, options: .atomic)
        }

        private func packageStamp(for packageURL: URL) -> String {
            DataAreaItems.withoutMaterializing {
                let jsonl = ConversationPackage.jsonlURL(package: packageURL)
                let jVals = try? jsonl.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                let jTime = jVals?.contentModificationDate?.timeIntervalSince1970 ?? 0
                let jSize = jVals?.fileSize ?? 0
                let attachmentsDir = packageURL.appendingPathComponent(ConversationFileFormat.attachmentsDirectoryName, isDirectory: true)
                let attCount = DataAreaItems.list(in: attachmentsDir).count
                let filesDir = ConversationPackage.filesURL(package: packageURL)
                let filesStamp = DataAreaItems.status(of: filesDir) == .downloaded ? Self.recursiveStamp(of: filesDir) : ""
                return "\(jSize)|\(String(format: "%.6f", jTime))|\(attCount)|\(filesStamp)"
            }
        }

        private func writeBackConversationChange(relativePath rel: String, mirrorURL: URL) throws {
            let area = resolveActiveArea()
            let realPackageURL = try requireConversation(rel, in: area, orNotDownloaded: true)
            let (editedData, _, editedId) = try Self.checked { try FilesConversationChange.contents(ofPackage: mirrorURL) }
            let nowMs = ConversationTimestamp.milliseconds(of: config.now())
            var merged: ConversationMerge.Result?
            func merge(_ edited: URL) throws {
                merged = try DataAreaFiles.writing(realPackageURL, options: .forMerging) { try FilesConversationChange.merge(edited, into: $0) }
            }
            if let areaId = area.copy?.areaId {
                let isHere = FDConvStore.packageStatus(of: realPackageURL) == .downloaded
                if isHere, let id = FDConvStore.conversationId(ofPackage: realPackageURL)?.lowercased(), id != editedId {
                    throw ConversationMerge.MergeError.headerMismatch([id, editedId].sorted())
                }
                try change(
                    FilesRequest(areaId: areaId, createdMs: nowMs, action: .editConversation, path: rel, conversationId: editedId),
                    payload: { _ = try FilesCopy.clonePackage(mirrorURL, to: $0) },
                    inCopy: { if isHere { try merge($0) } },
                )
            } else {
                try Self.checked { try merge(mirrorURL) }
            }
            guard let merged else { return }

            // Keep mirror synced with merged output and refresh stamp, unless the other app saved again meanwhile.
            let mirrorJSONL = ConversationPackage.jsonlURL(package: mirrorURL)
            if (try? Data(contentsOf: mirrorJSONL)) == editedData { try? merged.data.write(to: mirrorJSONL, options: .atomic) }
            let stamp = packageStamp(for: realPackageURL)
            let stampURL = mirrorURL.deletingLastPathComponent().appendingPathComponent(Self.mirrorStampSidecarName, isDirectory: false)
            try? Data(stamp.utf8).write(to: stampURL, options: .atomic)

            let updatedInfo = ConversationInfo(contents: merged.contents)
            let creationMs = merged.contents.header?.timestampMilliseconds
                ?? ConversationPackage.creationMilliseconds(fromRelativePath: rel)
                ?? nowMs
            updateTitleBridge { entries in
                let existing = entries[rel]
                entries[rel] = TitleBridgeEntry(
                    id: editedId,
                    title: updatedInfo.title ?? (existing?.isDate == true ? nil : existing?.title) ?? "",
                    creationMs: existing?.creationMs ?? creationMs,
                    modifiedMs: max(existing?.modifiedMs ?? 0, nowMs),
                )
            }
        }

        /// More of a conversation's file than this is not read at once: iOS ends an extension that uses much memory.
        private static let largestWholeRead = 4 << 20

        private func renameConversation(relativePath rel: String, toName rawName: String) throws -> MappedFileProviderEntry {
            let area = resolveActiveArea()
            let title = Self.stripExtension(rawName, ext: ConversationFileFormat.packageExtension)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty, !title.contains("/"), !title.contains("\0") else {
                throw SharedFilesError.invalidName(rawName)
            }

            let realPackageURL = try requireConversation(rel, in: area, orNotDownloaded: true)
            let jsonlURL = ConversationPackage.jsonlURL(package: realPackageURL)
            let nowMs = ConversationTimestamp.milliseconds(of: config.now())
            var renamed: FilesConversationChange.Rename?
            func rename(entryId: String) throws {
                renamed = try DataAreaFiles.writing(jsonlURL) { url in
                    let atMs = try FilesConversationChange.time(ofChangeTo: .init(ofFileAt: url), nowMs: nowMs)
                    return try FilesConversationChange.rename(url, to: title, atMs: atMs, entryId: entryId)
                }
            }
            if let areaId = area.copy?.areaId {
                let outline = conversationOutline(of: realPackageURL)
                let request = FilesRequest(
                    areaId: areaId, createdMs: time(ofChangeTo: outline, nowMs: nowMs) { $0.areaId == areaId && $0.path == rel },
                    action: .renameConversation, path: rel,
                    conversationId: knownConversationId(outline, rel), name: title,
                )
                // To write it into the file all of that is read. The request alone shows the new name too.
                let size = (try? jsonlURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
                try change(request, inCopy: { _ in if outline != nil, size <= Self.largestWholeRead { try rename(entryId: request.entryId) } })
            } else {
                try Self.checked { try rename(entryId: FDConvStore.newId()) }
            }

            if let renamed {
                updateTitleBridge { entries in
                    let existing = entries[rel]
                    entries[rel] = TitleBridgeEntry(
                        id: renamed.conversationId,
                        title: title,
                        creationMs: existing?.creationMs ?? renamed.creationMs ?? ConversationPackage.creationMilliseconds(fromRelativePath: rel) ?? nowMs,
                        modifiedMs: max(existing?.modifiedMs ?? 0, nowMs),
                    )
                }
            }

            let entry = try self.entry(for: .conversationPackage(rel))
            moveMirror(category: "conv", key: rel, toName: entry.name)
            if let folder = urlForItem(withPersistentIdentifier: MappedItemID.conversationFolder(rel).itemIdentifier) {
                moveMirror(category: "convfold", key: rel, toName: folder.lastPathComponent)
            }
            return entry
        }

        /// Nil for one FlowDown has not downloaded yet: the id it has in the app until then says nothing in the archive.
        private func knownConversationId(_ outline: FilesConversationChange.Outline?, _ rel: String) -> String? {
            let id = outline?.header?.id?.lowercased() ?? readTitleBridge()?.entries[rel]?.id.lowercased()
            return id.flatMap { ConversationDeletion.isValidMarkerConversationId($0) ? $0 : nil }
        }

        /// The time of a change made now. Later than what the file says, and than the `earlier` ones that wait: the copy does not
        /// always say those.
        private func time(ofChangeTo outline: FilesConversationChange.Outline?, nowMs: Int64, after earlier: (FilesRequest) -> Bool) -> Int64 {
            let atMs = outline.map { FilesConversationChange.time(ofChangeTo: $0, nowMs: nowMs) } ?? nowMs
            return config.requests.all().filter(earlier).map { ConversationTimestamp.after($0.createdMs) }.reduce(atMs, max)
        }

        /// Nil when the conversation is not here as a whole.
        private func conversationOutline(of packageURL: URL) -> FilesConversationChange.Outline? {
            guard FDConvStore.packageStatus(of: packageURL) == .downloaded else { return nil }
            return try? FilesConversationChange.Outline(ofFileAt: ConversationPackage.jsonlURL(package: packageURL))
        }

        private func deleteConversation(relativePath rel: String) throws {
            let area = resolveActiveArea()
            let convRoot = try area.folder(DataAreaLayout.conversations)
            let realPackageURL = convRoot.appendingPathComponent(rel, isDirectory: true)
            guard DataAreaItems.status(of: realPackageURL) != .missing else {
                throw SharedFilesError.noSuchItem(MappedItemID.conversationPackage(rel).rawIdentifier)
            }

            let outline = conversationOutline(of: realPackageURL)
            let conversationId = knownConversationId(outline, rel)
            let nowMs = ConversationTimestamp.milliseconds(of: config.now())

            if let areaId = area.copy?.areaId {
                // Later than all the person saw: only what came after the delete can keep the conversation. Also than what comes into
                // this file from another one of the conversation, deleted before it.
                let atMs = time(ofChangeTo: outline, nowMs: nowMs) {
                    $0.areaId == areaId && ($0.path == rel || $0.isForOneFile && $0.conversationId == conversationId)
                }
                var request = FilesRequest(areaId: areaId, createdMs: atMs, action: .deleteConversation, path: rel, conversationId: conversationId)
                // When it cannot be told here, FlowDown looks for others itself.
                if let conversationId, (try? FilesExtraCopy.others(of: conversationId, besides: rel, root: convRoot))?.isEmpty == false {
                    request.limitToOneFile()
                }
                try change(request) { _ in try Self.removeFromCopy(realPackageURL) }
            } else {
                guard let conversationId else {
                    throw MappedFileProviderError.invalidDocument("Cannot determine valid conversation ID for deletion")
                }
                registerLocalStateIfNeeded(forConversationsRoot: convRoot)
                let others = try FilesExtraCopy.others(of: conversationId, besides: rel, root: convRoot)
                if others.isEmpty {
                    // The marker first, so a delete that stops half-way is finished, not undone.
                    try ConversationDeletion.writeMarker(at: ConversationDeletion.markerURL(root: convRoot, conversationId: conversationId), deletedAt: nowMs)
                    try DataAreaFiles.remove(realPackageURL)
                } else if case let .notDownloaded(url) = try Self.checked({ try FilesExtraCopy.remove(realPackageURL, others: others) }) {
                    throw notDownloaded(url)
                }
            }

            for category in ["conv", "convfold", "convfile"] { removeMirrorSlot(category: category, key: rel) }
            removeConversationUserMirrors(forPackage: rel)
            let items = [MappedItemID.conversationPackage(rel), .conversationFolder(rel)].map(\.rawIdentifier), files = MappedItemID.conversationFile(rel, name: "").rawIdentifier
            try? unsaved.clear { items.contains($0) || $0.hasPrefix(files) }
            updateTitleBridge { entries in
                entries.removeValue(forKey: rel)
            }
        }

        private static func removeFromCopy(_ url: URL) throws {
            for url in [url, FilesCopy.placeholderURL(for: url)] {
                do { try FileManager.default.removeItem(at: url) } catch CocoaError.fileNoSuchFile {}
            }
        }

        private func importConversation(from sourceURL: URL) throws -> (entry: MappedFileProviderEntry, changedContainers: [NSFileProviderItemIdentifier]) {
            let area = resolveActiveArea()
            let convRoot = try area.folder(DataAreaLayout.conversations)

            let hasPackageExt = sourceURL.pathExtension.lowercased() == ConversationFileFormat.packageExtension
            let stagedName = hasPackageExt
                ? "import-\(UUID().uuidString).\(ConversationFileFormat.packageExtension)"
                : "import-\(UUID().uuidString)"
            let staged = FileManager.default.temporaryDirectory
                .appendingPathComponent(stagedName, isDirectory: true)
            defer { try? FileManager.default.removeItem(at: staged) }
            try DataAreaFiles.reading(sourceURL) { try FileManager.default.copyItem(at: $0, to: staged) }
            let (_, contents, id) = try Self.checked { try FilesConversationChange.contents(ofConversationFromOutside: staged) }
            let creationMs = try Self.checked { try FilesConversationChange.creationMs(ofConversationFromOutside: contents) }
            let nowMs = ConversationTimestamp.milliseconds(of: config.now())
            var target = DataAreaItems.withoutMaterializing { FDConvStore.existingPackage(conversationId: id, root: convRoot) }
                ?? ConversationPackage.packageURL(
                    root: convRoot, conversationId: id, creationMilliseconds: creationMs,
                )
            var imported: FilesConversationChange.Import?
            func importPackage(_ source: URL) throws {
                let step = try FilesConversationChange.importPackage(source, root: convRoot) { target, write in
                    try DataAreaFiles.writing(target, options: .forMerging, write)
                }
                switch step {
                case let .imported(result):
                    imported = result
                    target = result.package
                case let .notDownloaded(url):
                    // Only written down is it taken in later.
                    guard area.copy != nil else { throw notDownloaded(url) }
                    // The conversation it goes into, which iCloud still has.
                    if url.pathExtension == ConversationFileFormat.packageExtension { target = url }
                }
            }
            if let areaId = area.copy?.areaId {
                guard let path = FDConvStore.relativePath(ofPackage: target, root: convRoot) else {
                    throw MappedFileProviderError.invalidDocument("Failed to compute relative path for imported conversation")
                }
                var request = try change(
                    FilesRequest(areaId: areaId, createdMs: nowMs, action: .importConversation, path: path, conversationId: id),
                    payload: { try FileManager.default.copyItem(at: staged, to: $0) },
                    inCopy: importPackage,
                )
                if let shown = FDConvStore.relativePath(ofPackage: target, root: convRoot), shown != path {
                    // It is another one in the copy, and only a request for that path keeps it there. Fails when FlowDown was faster.
                    request.path = shown
                    try? config.requests.update(request)
                }
            } else {
                registerLocalStateIfNeeded(forConversationsRoot: convRoot)
                try Self.checked { try importPackage(staged) }
            }

            guard let relPath = FDConvStore.relativePath(ofPackage: target, root: convRoot) else {
                throw MappedFileProviderError.invalidDocument("Failed to compute relative path for imported conversation")
            }
            if let imported {
                updateTitleBridge { entries in
                    entries[relPath] = TitleBridgeEntry(
                        id: imported.conversationId,
                        title: imported.title ?? "",
                        creationMs: imported.creationMs,
                        modifiedMs: nowMs,
                    )
                }
            }

            let itemEntry = try entry(for: .conversationPackage(relPath))
            let pkgID = MappedItemID.conversationPackage(relPath)
            var containers: [NSFileProviderItemIdentifier] = [MappedRootKind.conversations.itemIdentifier, pkgID.parent.itemIdentifier]
            if case .conversationDir = pkgID.parent.parent {
                containers.append(pkgID.parent.parent.itemIdentifier)
            }
            return (itemEntry, containers)
        }

        // MARK: - Cloud Models Implementation

        private static func reason(_ refused: FilesCopyState.RefusedModel) -> FilesReason {
            switch refused.reason {
            case .keepsKey: .modelKeepsKey
            case .damaged: .modelDamaged
            case .unreadable: .modelUnreadable(FilesErrorCause(domain: refused.errorDomain ?? NSCocoaErrorDomain, code: refused.errorCode ?? CocoaError.fileReadUnknown.rawValue))
            }
        }

        /// Throws when the model cannot be read here: it is gone, FlowDown may not hand it out, or iCloud still has it.
        private func requireModel(_ fileName: String, in area: ResolvedDataArea, orNotDownloaded: Bool = false) throws -> URL {
            let url = try area.folder(DataAreaLayout.models).appendingPathComponent(fileName, isDirectory: false)
            if let refused = area.copy?.refusedModels[fileName] { throw MappedFileProviderError.unavailable(Self.reason(refused)) }
            let status = DataAreaItems.status(of: url)
            if status == .missing { throw SharedFilesError.noSuchItem(fileName) }
            if status == .notDownloaded, area.isUbiquitous, !orNotDownloaded { throw notDownloaded(url) }
            return url
        }

        /// Reads a model file. Throws the reason when nothing of it may be handed out.
        private func readCloudModel(at url: URL) throws -> (payload: FilesModelPayload, data: Data, isCleaned: Bool) {
            let data: Data
            do { data = try DataAreaFiles.reading(url, config.readModelFile) } catch {
                let reason = FilesReason.modelUnreadable(FilesErrorCause(error))
                logOnce(reason)
                throw MappedFileProviderError.unavailable(reason)
            }
            switch FilesModelFile(data: data) {
            case let .usable(payload, data, isCleaned):
                return (payload, data, isCleaned)
            case let .unusable(keepsKey, _, _):
                let reason: FilesReason = keepsKey ? .modelKeepsKey : .modelDamaged
                logOnce(reason)
                throw MappedFileProviderError.unavailable(reason)
            }
        }

        /// A model file's own contents, for changing it. Throws the reason when it still holds a key too: what Files has is a
        /// copy without it, and writing that back would lose the key.
        private func readChangeableCloudModel(at url: URL) throws -> FilesModelPayload {
            let model = try readCloudModel(at: url)
            guard !model.isCleaned else { throw MappedFileProviderError.unavailable(.modelKeepsKey) }
            return model.payload
        }

        /// The model's own contents, or nil when they are not here. In the copy it never holds a key.
        private func changeableCloudModelIfHere(at url: URL) throws -> FilesModelPayload? {
            DataAreaItems.status(of: url) == .downloaded ? try readChangeableCloudModel(at: url) : nil
        }

        /// The time of a change made now to `model`: later than what it says.
        private func time(ofChangeTo model: FilesModelPayload?) -> Int64 {
            max(ConversationTimestamp.milliseconds(of: config.now()), ConversationTimestamp.after(model?.effectiveModifiedMs ?? 0))
        }

        /// Every model that is not deleted. One that cannot be handed out is listed too, and opening it tells why.
        private func listCloudModelEntries(area: ResolvedDataArea) throws -> [MappedFileProviderEntry] {
            let modelsURL = try area.folder(DataAreaLayout.models)
            let deletedURL = try area.folder(DataAreaLayout.deleted)
            return try DataAreaItems.withoutMaterializing {
                var listed: ListedNames?
                defer { remember(listed, inside: MappedRootKind.cloudModels.rawValue) }
                // As for conversations.
                var stamps = [modelsURL.path: Self.stamp(modelsURL) ?? "", deletedURL.path: Self.stamp(deletedURL) ?? ""]
                var isTraceable = true
                var deletedIds: Set<String> = []
                for item in try items(in: deletedURL) where !item.isDirectory {
                    if let parsed = SmallFileKind.parseMarkerName(item.name), parsed.kind == .model {
                        deletedIds.insert(parsed.id.lowercased())
                    }
                }

                struct ModelCandidate {
                    let fileName: String
                    var objectId: String
                    var displayName: String
                    var size: Int64 = 0
                    var creationDate: Date?
                    var modificationDate: Date?
                    var isDownloaded = true
                    var capabilities: NSFileProviderItemCapabilities = [.allowsReading, .allowsDeleting]
                }
                var candidates: [ModelCandidate] = []
                let waiting = waitingChanges(in: area, kind: .cloudModel)

                for item in try items(in: modelsURL) where !item.isDirectory {
                    guard let objectId = SmallFileKind.model.parseFileName(item.name), !waiting.deleted.contains(item.name),
                          area.copy?.refusedModels[item.name] == nil
                    else { continue }
                    guard !deletedIds.contains(objectId.lowercased()) else { continue }

                    var candidate = ModelCandidate(fileName: item.name, objectId: objectId, displayName: objectId)
                    defer {
                        if let name = waiting.names[item.name] { candidate.displayName = name }
                        candidates.append(candidate)
                    }
                    var data: Data?
                    var failure: FilesErrorCause?
                    if item.status == .downloaded, !item.isPlaceholder {
                        stamps[item.url.path] = Self.stamp(item.url) ?? ""
                        do { data = try config.readModelFile(item.url) } catch { failure = FilesErrorCause(error) }
                    }
                    if data == nil, !item.isPlaceholder { isTraceable = false }
                    let values = try? item.url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey, .fileSizeKey])
                    guard let data else {
                        if let failure, !failure.isNotDownloaded {
                            candidate.size = Int64(values?.fileSize ?? 0)
                            candidate.creationDate = values?.creationDate
                            candidate.modificationDate = values?.contentModificationDate
                            logOnce(.modelUnreadable(failure))
                        } else {
                            candidate.isDownloaded = false
                            candidate.capabilities.formUnion([.allowsWriting, .allowsRenaming])
                        }
                        continue
                    }

                    let payload: FilesModelPayload?
                    switch FilesModelFile(data: data) {
                    case let .usable(usable, contents, isCleaned):
                        payload = usable
                        candidate.displayName = usable.displayName
                        candidate.size = Int64(contents.count)
                        if !isCleaned { candidate.capabilities.formUnion([.allowsWriting, .allowsRenaming]) }
                    case let .unusable(keepsKey, known, name):
                        payload = known
                        if let name { candidate.displayName = name }
                        candidate.size = Int64(data.count)
                        logOnce(keepsKey ? .modelKeepsKey : .modelDamaged)
                    }

                    candidate.creationDate = payload?.creationDate ?? values?.creationDate
                    // The copy's file is as old as the copy.
                    candidate.modificationDate = area.copy != nil && payload?.modificationDate != nil ? payload?.modificationDate
                        : [payload?.modificationDate, values?.contentModificationDate].compactMap(\.self).max()
                    if let payload, !payload.objectId.isEmpty { candidate.objectId = payload.objectId }
                }
                for (fileName, refused) in area.copy?.refusedModels ?? [:] where !waiting.deleted.contains(fileName) {
                    guard let objectId = SmallFileKind.model.parseFileName(fileName) else { continue }
                    var candidate = ModelCandidate(fileName: fileName, objectId: objectId, displayName: refused.name ?? objectId)
                    candidate.modificationDate = refused.modifiedMs.map { Date(timeIntervalSince1970: TimeInterval($0) / 1000) }
                    candidates.append(candidate)
                    logOnce(Self.reason(refused))
                }

                let names = MappedFilenameSanitizer.assignDisplayNames(
                    items: candidates.map {
                        (
                            key: $0.fileName,
                            title: $0.displayName,
                            fallbackStem: $0.objectId,
                            shortId: ConversationPackage.shortId($0.objectId),
                        )
                    },
                    fileExtension: SmallFileKind.model.fileExtension,
                )
                if isTraceable { listed = ListedNames(root: area.root, copy: area.copy, waiting: waiting, stamps: stamps, names: names) }

                return withUnsavedReasons(candidates.map { model in
                    let displayFileName = names[model.fileName] ?? model.fileName
                    let isDownloadedFlag: Bool? = area.isUbiquitous ? model.isDownloaded : nil
                    let isDownloadingFlag: Bool? = area.isUbiquitous ? false : nil
                    return MappedFileProviderEntry(
                        identifier: MappedItemID.cloudModel(model.fileName).rawIdentifier,
                        parentIdentifier: MappedRootKind.cloudModels.rawValue,
                        name: displayFileName,
                        isDirectory: false,
                        typeIdentifier: MappedFileProviderContract.cloudModelUTTypeIdentifier,
                        size: model.size,
                        creationDate: model.creationDate,
                        modificationDate: model.modificationDate,
                        childCount: nil,
                        isDownloaded: isDownloadedFlag,
                        isDownloading: isDownloadingFlag,
                        capabilities: model.capabilities,
                    )
                })
            }
        }

        /// Puts what Files may have of a model file at `mirrorURL`. When that is nothing, no earlier copy stays there and the
        /// reason is thrown.
        private func materializeCloudModel(fileName: String, to mirrorURL: URL) throws {
            let area = resolveActiveArea()
            let data: Data
            do { data = try readCloudModel(at: requireModel(fileName, in: area)).data } catch {
                try? FileManager.default.removeItem(at: mirrorURL)
                throw error
            }
            try FileManager.default.createDirectory(at: mirrorURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: mirrorURL, options: .atomic)
        }

        private func writeBackCloudModelChange(fileName: String, mirrorURL: URL) throws {
            let area = resolveActiveArea()
            guard let expectedObjectId = SmallFileKind.model.parseFileName(fileName) else {
                throw SharedFilesError.noSuchItem(MappedItemID.cloudModel(fileName).rawIdentifier)
            }
            // What the person wrote first: what is wrong with it can be told also when the data cannot be reached.
            let editedData = try Data(contentsOf: mirrorURL)
            let edited = try Self.checked { try FilesModelFile.edited(editedData) }
            let realURL = try area.folder(DataAreaLayout.models).appendingPathComponent(fileName, isDirectory: false)
            if area.copy?.refusedModels[fileName] != nil { _ = try requireModel(fileName, in: area) }
            let existing = area.copy == nil && DataAreaItems.status(of: realURL) != .missing
                ? try readChangeableCloudModel(at: realURL) : try changeableCloudModelIfHere(at: realURL)
            let atMs = time(ofChangeTo: existing)
            let updatedData = try edited.updating(objectId: expectedObjectId, modifiedMs: atMs).encoded()
            guard !CloudModelSecretSanitizer.hasPlaintextSecrets(in: updatedData) else {
                throw MappedFileProviderError.plaintextSecretsRejected
            }
            if let areaId = area.copy?.areaId {
                try change(
                    FilesRequest(areaId: areaId, createdMs: atMs, action: .editModel, path: fileName),
                    payload: { try updatedData.write(to: $0) },
                    inCopy: { _ in if existing != nil { try DataAreaFiles.writeSmallFile(updatedData, to: realURL) } },
                )
            } else {
                try DataAreaFiles.writeSmallFile(updatedData, to: realURL)
            }
            if (try? Data(contentsOf: mirrorURL)) == editedData { try? updatedData.write(to: mirrorURL, options: .atomic) }
        }

        private func renameCloudModel(fileName: String, toName rawName: String) throws -> MappedFileProviderEntry {
            let area = resolveActiveArea()
            let newName = Self.stripExtension(rawName, ext: SmallFileKind.model.fileExtension)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !newName.isEmpty, !newName.contains("/"), !newName.contains("\0") else {
                throw SharedFilesError.invalidName(rawName)
            }

            let realURL = try requireModel(fileName, in: area, orNotDownloaded: true)
            if let areaId = area.copy?.areaId {
                let existing = try changeableCloudModelIfHere(at: realURL)
                let atMs = time(ofChangeTo: existing)
                try change(FilesRequest(areaId: areaId, createdMs: atMs, action: .renameModel, path: fileName, name: newName)) { _ in
                    guard let existing else { return }
                    try DataAreaFiles.writeSmallFile(existing.updating(name: newName, modifiedMs: atMs).encoded(), to: realURL)
                }
            } else {
                let existing = try readChangeableCloudModel(at: realURL)
                try DataAreaFiles.writeSmallFile(existing.updating(name: newName, modifiedMs: time(ofChangeTo: existing)).encoded(), to: realURL)
            }

            let entry = try self.entry(for: .cloudModel(fileName))
            moveMirror(category: "cmodel", key: fileName, toName: entry.name)
            return entry
        }

        private func deleteCloudModel(fileName: String) throws {
            let area = resolveActiveArea()
            let deletedURL = try area.folder(DataAreaLayout.deleted)
            let realURL = try area.folder(DataAreaLayout.models).appendingPathComponent(fileName, isDirectory: false)
            guard let objectId = SmallFileKind.model.parseFileName(fileName),
                  DataAreaItems.status(of: realURL) != .missing || area.copy?.refusedModels[fileName] != nil
            else {
                throw SharedFilesError.noSuchItem(MappedItemID.cloudModel(fileName).rawIdentifier)
            }

            if let areaId = area.copy?.areaId {
                let refusedMs = area.copy?.refusedModels[fileName]?.modifiedMs.map(ConversationTimestamp.after) ?? 0
                let atMs = max(time(ofChangeTo: try? changeableCloudModelIfHere(at: realURL)), refusedMs)
                try change(FilesRequest(areaId: areaId, createdMs: atMs, action: .deleteModel, path: fileName)) { _ in
                    try Self.removeFromCopy(realURL)
                }
            } else {
                // The marker first, so a delete that stops half-way is finished, not undone.
                try DataAreaFiles.writeSmallFile(Data(), to: deletedURL.appendingPathComponent(SmallFileKind.model.fileName(for: objectId), isDirectory: false))
                try DataAreaFiles.remove(realURL)
            }

            removeMirrorSlot(category: "cmodel", key: fileName)
            try? unsaved.set(nil, for: MappedItemID.cloudModel(fileName).rawIdentifier)
        }

        private func importCloudModel(from sourceURL: URL) throws -> MappedFileProviderEntry {
            guard sourceURL.pathExtension.lowercased() != SmallFileKind.managedModel.fileExtension else {
                throw MappedFileProviderError.invalidDocument("Subscription model files cannot be imported into Cloud Models")
            }
            let area = resolveActiveArea()
            let modelsURL = try area.folder(DataAreaLayout.models)
            let deletedURL = try area.folder(DataAreaLayout.deleted)

            let data = try DataAreaFiles.read(sourceURL)
            if (try? ManagedModelFile.decode(from: data)) != nil {
                throw MappedFileProviderError.invalidDocument("Subscription model files cannot be imported into Cloud Models")
            }
            // CRITICAL SECRET GUARD: reject any imported .fdmodel containing plaintext secrets or corrupt payload.
            let payload = try Self.checked { try FilesModelFile.edited(data) }
            guard SmallFileKind.isValidObjectId(payload.objectId) else {
                throw MappedFileProviderError.invalidDocument("Cloud model objectId is invalid")
            }

            if let areaId = area.copy?.areaId {
                let fileName = SmallFileKind.model.fileName(for: payload.objectId)
                let realURL = modelsURL.appendingPathComponent(fileName, isDirectory: false)
                if area.copy?.refusedModels[fileName] != nil { _ = try requireModel(fileName, in: area) }
                let atMs = try time(ofChangeTo: changeableCloudModelIfHere(at: realURL))
                let imported = try payload.updating(modifiedMs: atMs).encoded()
                try change(
                    FilesRequest(areaId: areaId, createdMs: atMs, action: .importModel, path: fileName),
                    payload: { try imported.write(to: $0) },
                    inCopy: { _ in
                        guard DataAreaItems.status(of: realURL) != .notDownloaded else { return }
                        try DataAreaFiles.writeSmallFile(imported, to: realURL)
                    },
                )
                return try entry(for: .cloudModel(fileName))
            }

            // Small-file tombstones always win: if Deleted/<id>.fdmodel exists, assign a fresh objectId so it isn't immediately purged.
            var targetObjectId = payload.objectId
            let existingDeletedMarker = deletedURL.appendingPathComponent(SmallFileKind.model.fileName(for: targetObjectId), isDirectory: false)
            let isDeleted = DataAreaItems.status(of: existingDeletedMarker) != .missing
                || DataAreaItems.list(in: deletedURL).contains {
                    guard let parsed = SmallFileKind.parseMarkerName($0.name) else { return false }
                    return parsed.kind == .model && parsed.id.lowercased() == targetObjectId.lowercased()
                }
            let finalData: Data
            if isDeleted {
                targetObjectId = UUID().uuidString
                finalData = try payload.updating(objectId: targetObjectId, modifiedMs: time(ofChangeTo: payload)).encoded()
            } else {
                finalData = try payload.encoded()
            }

            let fileName = SmallFileKind.model.fileName(for: targetObjectId)
            let targetURL = modelsURL.appendingPathComponent(fileName, isDirectory: false)
            // Never over a model file that still holds its key, or is damaged and may hold it, which would be lost: the copies
            // Files has come without it.
            if DataAreaItems.status(of: targetURL) != .missing { _ = try readChangeableCloudModel(at: targetURL) }
            try DataAreaFiles.writeSmallFile(finalData, to: targetURL)

            return try entry(for: .cloudModel(fileName))
        }

        // MARK: - Subscription Models Implementation

        private func requireSubscriptionModel(_ fileName: String, in area: ResolvedDataArea, orNotDownloaded: Bool = false) throws -> URL {
            let url = try area.folder(DataAreaLayout.managedModels).appendingPathComponent(fileName, isDirectory: false)
            if let refused = area.copy?.refusedSubscriptionModels[fileName] { throw MappedFileProviderError.unavailable(Self.reason(refused)) }
            let status = DataAreaItems.status(of: url)
            if status == .missing { throw SharedFilesError.noSuchItem(fileName) }
            if status == .notDownloaded, area.isUbiquitous, !orNotDownloaded { throw notDownloaded(url) }
            return url
        }

        private func readSubscriptionModel(at url: URL) throws -> (file: ManagedModelFile, data: Data) {
            let data: Data
            do { data = try DataAreaFiles.reading(url, config.readModelFile) } catch {
                let reason = FilesReason.modelUnreadable(FilesErrorCause(error))
                logOnce(reason)
                throw MappedFileProviderError.unavailable(reason)
            }
            switch FilesManagedModelFile(data: data) {
            case let .usable(file, safeData):
                return (file, safeData)
            case let .unusable(keepsKey, _, _):
                let reason: FilesReason = keepsKey ? .modelKeepsKey : .modelDamaged
                logOnce(reason)
                throw MappedFileProviderError.unavailable(reason)
            }
        }

        private func time(ofChangeTo model: ManagedModelFile?) -> Int64 {
            max(ConversationTimestamp.milliseconds(of: config.now()), ConversationTimestamp.after(model?.effectiveModifiedMs ?? 0))
        }

        private func listSubscriptionModelEntries(area: ResolvedDataArea) throws -> [MappedFileProviderEntry] {
            let managedModelsURL = try area.folder(DataAreaLayout.managedModels)
            let deletedURL = try area.folder(DataAreaLayout.deleted)
            return try DataAreaItems.withoutMaterializing {
                var listed: ListedNames?
                defer { remember(listed, inside: MappedRootKind.subscriptionModels.rawValue) }
                var stamps = [managedModelsURL.path: Self.stamp(managedModelsURL) ?? "", deletedURL.path: Self.stamp(deletedURL) ?? ""]
                var isTraceable = true
                var deletedIds: Set<String> = []
                for item in try items(in: deletedURL) where !item.isDirectory {
                    if let parsed = SmallFileKind.parseMarkerName(item.name), parsed.kind == .managedModel {
                        deletedIds.insert(parsed.id.lowercased())
                    }
                }

                struct SubscriptionModelCandidate {
                    let fileName: String
                    var objectId: String
                    var displayName: String
                    var size: Int64 = 0
                    var creationDate: Date?
                    var modificationDate: Date?
                    var isDownloaded = true
                    var capabilities: NSFileProviderItemCapabilities = [.allowsReading, .allowsDeleting]
                }
                var candidates: [SubscriptionModelCandidate] = []
                let waiting = waitingChanges(in: area, kind: .subscriptionModel)

                for item in try items(in: managedModelsURL) where !item.isDirectory {
                    guard let objectId = SmallFileKind.managedModel.parseFileName(item.name),
                          !waiting.deleted.contains(item.name),
                          area.copy?.refusedSubscriptionModels[item.name] == nil
                    else { continue }
                    guard !deletedIds.contains(objectId.lowercased()) else { continue }

                    var candidate = SubscriptionModelCandidate(fileName: item.name, objectId: objectId, displayName: objectId)
                    defer { candidates.append(candidate) }

                    var data: Data?
                    var failure: FilesErrorCause?
                    if item.status == .downloaded, !item.isPlaceholder {
                        stamps[item.url.path] = Self.stamp(item.url) ?? ""
                        do { data = try config.readModelFile(item.url) } catch { failure = FilesErrorCause(error) }
                    }
                    if data == nil, !item.isPlaceholder { isTraceable = false }
                    let values = try? item.url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey, .fileSizeKey])
                    guard let data else {
                        if let failure, !failure.isNotDownloaded {
                            candidate.size = Int64(values?.fileSize ?? 0)
                            candidate.creationDate = values?.creationDate
                            candidate.modificationDate = values?.contentModificationDate
                            logOnce(.modelUnreadable(failure))
                        } else {
                            candidate.isDownloaded = false
                            candidate.capabilities.insert(.allowsWriting)
                        }
                        continue
                    }

                    let decodedFile: ManagedModelFile?
                    switch FilesManagedModelFile(data: data) {
                    case let .usable(file, safeData):
                        decodedFile = file
                        candidate.displayName = FilesManagedModelFile.displayTitle(for: file)
                        candidate.size = Int64(safeData.count)
                        if FilesManagedModelFile.isKnownProvider(file.provider) {
                            candidate.capabilities.insert(.allowsWriting)
                        }
                    case let .unusable(keepsKey, known, name):
                        decodedFile = known
                        if let name { candidate.displayName = name }
                        candidate.size = Int64(data.count)
                        logOnce(keepsKey ? .modelKeepsKey : .modelDamaged)
                    }

                    candidate.creationDate = decodedFile?.creation ?? values?.creationDate
                    let payloadModDate = decodedFile.map { Date(timeIntervalSince1970: TimeInterval($0.effectiveModifiedMs) / 1000.0) }
                    candidate.modificationDate = area.copy != nil && payloadModDate != nil ? payloadModDate
                        : [payloadModDate, values?.contentModificationDate].compactMap(\.self).max()
                    if let decodedFile, !decodedFile.objectId.isEmpty { candidate.objectId = decodedFile.objectId }
                }

                for (fileName, refused) in area.copy?.refusedSubscriptionModels ?? [:] where !waiting.deleted.contains(fileName) {
                    guard let objectId = SmallFileKind.managedModel.parseFileName(fileName) else { continue }
                    var candidate = SubscriptionModelCandidate(fileName: fileName, objectId: objectId, displayName: refused.name ?? objectId)
                    candidate.modificationDate = refused.modifiedMs.map { Date(timeIntervalSince1970: TimeInterval($0) / 1000) }
                    candidates.append(candidate)
                    logOnce(Self.reason(refused))
                }

                let names = MappedFilenameSanitizer.assignDisplayNames(
                    items: candidates.map {
                        (
                            key: $0.fileName,
                            title: $0.displayName,
                            fallbackStem: $0.objectId,
                            shortId: ConversationPackage.shortId($0.objectId),
                        )
                    },
                    fileExtension: SmallFileKind.managedModel.fileExtension,
                )
                if isTraceable { listed = ListedNames(root: area.root, copy: area.copy, waiting: waiting, stamps: stamps, names: names) }

                return withUnsavedReasons(candidates.map { model in
                    let displayFileName = names[model.fileName] ?? model.fileName
                    let isDownloadedFlag: Bool? = area.isUbiquitous ? model.isDownloaded : nil
                    let isDownloadingFlag: Bool? = area.isUbiquitous ? false : nil
                    return MappedFileProviderEntry(
                        identifier: MappedItemID.subscriptionModel(model.fileName).rawIdentifier,
                        parentIdentifier: MappedRootKind.subscriptionModels.rawValue,
                        name: displayFileName,
                        isDirectory: false,
                        typeIdentifier: MappedFileProviderContract.subscriptionModelUTTypeIdentifier,
                        size: model.size,
                        creationDate: model.creationDate,
                        modificationDate: model.modificationDate,
                        childCount: nil,
                        isDownloaded: isDownloadedFlag,
                        isDownloading: isDownloadingFlag,
                        capabilities: model.capabilities,
                    )
                })
            }
        }

        private func materializeSubscriptionModel(fileName: String, to mirrorURL: URL) throws {
            let area = resolveActiveArea()
            let data: Data
            do { data = try readSubscriptionModel(at: requireSubscriptionModel(fileName, in: area)).data } catch {
                try? FileManager.default.removeItem(at: mirrorURL)
                throw error
            }
            try FileManager.default.createDirectory(at: mirrorURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: mirrorURL, options: .atomic)
        }

        private func writeBackSubscriptionModelChange(fileName: String, mirrorURL: URL) throws {
            let area = resolveActiveArea()
            guard let expectedObjectId = SmallFileKind.managedModel.parseFileName(fileName) else {
                throw SharedFilesError.noSuchItem(MappedItemID.subscriptionModel(fileName).rawIdentifier)
            }
            let editedData = try Data(contentsOf: mirrorURL)
            let edited = try Self.checked { try FilesManagedModelFile.edited(editedData) }
            let realURL = try area.folder(DataAreaLayout.managedModels).appendingPathComponent(fileName, isDirectory: false)
            if area.copy?.refusedSubscriptionModels[fileName] != nil { _ = try requireSubscriptionModel(fileName, in: area) }
            let existing: ManagedModelFile? = if area.copy == nil, DataAreaItems.status(of: realURL) != .missing {
                try readSubscriptionModel(at: realURL).file
            } else if DataAreaItems.status(of: realURL) == .downloaded {
                try readSubscriptionModel(at: realURL).file
            } else {
                nil
            }
            if let existing, !FilesManagedModelFile.isKnownProvider(existing.provider) {
                throw MappedFileProviderError.unsupportedOperation("Subscription models from unknown providers cannot be modified")
            }
            let atMs = time(ofChangeTo: existing)
            let updated = FilesManagedModelFile.updating(edited, objectId: expectedObjectId, modifiedMs: atMs)
            let updatedData = try updated.encode()
            guard !FilesManagedModelFile.hasCredentialKeys(in: updatedData) else {
                throw MappedFileProviderError.plaintextSecretsRejected
            }
            if let areaId = area.copy?.areaId {
                try change(
                    FilesRequest(areaId: areaId, createdMs: atMs, action: .editSubscriptionModel, path: fileName),
                    payload: { try updatedData.write(to: $0) },
                    inCopy: { _ in if existing != nil { try DataAreaFiles.writeSmallFile(updatedData, to: realURL) } },
                )
            } else {
                try DataAreaFiles.writeSmallFile(updatedData, to: realURL)
            }
            if (try? Data(contentsOf: mirrorURL)) == editedData { try? updatedData.write(to: mirrorURL, options: .atomic) }
        }

        private func deleteSubscriptionModel(fileName: String) throws {
            let area = resolveActiveArea()
            let deletedURL = try area.folder(DataAreaLayout.deleted)
            let realURL = try area.folder(DataAreaLayout.managedModels).appendingPathComponent(fileName, isDirectory: false)
            guard let objectId = SmallFileKind.managedModel.parseFileName(fileName),
                  DataAreaItems.status(of: realURL) != .missing || area.copy?.refusedSubscriptionModels[fileName] != nil
            else {
                throw SharedFilesError.noSuchItem(MappedItemID.subscriptionModel(fileName).rawIdentifier)
            }

            if let areaId = area.copy?.areaId {
                let refusedMs = area.copy?.refusedSubscriptionModels[fileName]?.modifiedMs.map(ConversationTimestamp.after) ?? 0
                let existing = DataAreaItems.status(of: realURL) == .downloaded ? (try? readSubscriptionModel(at: realURL).file) : nil
                let atMs = max(time(ofChangeTo: existing), refusedMs)
                try change(FilesRequest(areaId: areaId, createdMs: atMs, action: .deleteSubscriptionModel, path: fileName)) { _ in
                    try Self.removeFromCopy(realURL)
                }
            } else {
                try DataAreaFiles.writeSmallFile(Data(), to: deletedURL.appendingPathComponent(SmallFileKind.managedModel.fileName(for: objectId), isDirectory: false))
                try DataAreaFiles.remove(realURL)
            }

            removeMirrorSlot(category: "smodel", key: fileName)
            try? unsaved.set(nil, for: MappedItemID.subscriptionModel(fileName).rawIdentifier)
        }

        private func importSubscriptionModel(from sourceURL: URL) throws -> MappedFileProviderEntry {
            guard sourceURL.pathExtension.lowercased() == SmallFileKind.managedModel.fileExtension else {
                throw MappedFileProviderError.invalidDocument("Only .\(SmallFileKind.managedModel.fileExtension) files can be imported into Subscription Models")
            }
            let area = resolveActiveArea()
            let managedModelsURL = try area.folder(DataAreaLayout.managedModels)
            let deletedURL = try area.folder(DataAreaLayout.deleted)

            let data = try DataAreaFiles.read(sourceURL)
            let payload = try Self.checked { try FilesManagedModelFile.edited(data) }

            if let areaId = area.copy?.areaId {
                let fileName = SmallFileKind.managedModel.fileName(for: payload.objectId)
                let realURL = managedModelsURL.appendingPathComponent(fileName, isDirectory: false)
                if area.copy?.refusedSubscriptionModels[fileName] != nil { _ = try requireSubscriptionModel(fileName, in: area) }
                let existing = DataAreaItems.status(of: realURL) == .downloaded ? try readSubscriptionModel(at: realURL).file : nil
                if let existing, !FilesManagedModelFile.isKnownProvider(existing.provider) {
                    throw MappedFileProviderError.unsupportedOperation("Subscription models from unknown providers cannot be modified")
                }
                let atMs = time(ofChangeTo: existing)
                let imported = try FilesManagedModelFile.updating(payload, modifiedMs: atMs).encode()
                guard !FilesManagedModelFile.hasCredentialKeys(in: imported) else {
                    throw MappedFileProviderError.plaintextSecretsRejected
                }
                try change(
                    FilesRequest(areaId: areaId, createdMs: atMs, action: .importSubscriptionModel, path: fileName),
                    payload: { try imported.write(to: $0) },
                    inCopy: { _ in
                        guard DataAreaItems.status(of: realURL) != .notDownloaded else { return }
                        try DataAreaFiles.writeSmallFile(imported, to: realURL)
                    },
                )
                return try entry(for: .subscriptionModel(fileName))
            }

            // Small-file tombstones always win: if Deleted/<id>.fdmm exists, assign a fresh objectId so it isn't immediately purged.
            var targetObjectId = payload.objectId
            let existingDeletedMarker = deletedURL.appendingPathComponent(SmallFileKind.managedModel.fileName(for: targetObjectId), isDirectory: false)
            let isDeleted = DataAreaItems.status(of: existingDeletedMarker) != .missing
                || DataAreaItems.list(in: deletedURL).contains {
                    guard let parsed = SmallFileKind.parseMarkerName($0.name) else { return false }
                    return parsed.kind == .managedModel && parsed.id.lowercased() == targetObjectId.lowercased()
                }
            let fileName: String
            let targetURL: URL
            let finalFile: ManagedModelFile
            if isDeleted {
                targetObjectId = UUID().uuidString
                fileName = SmallFileKind.managedModel.fileName(for: targetObjectId)
                targetURL = managedModelsURL.appendingPathComponent(fileName, isDirectory: false)
                finalFile = FilesManagedModelFile.updating(payload, objectId: targetObjectId, modifiedMs: time(ofChangeTo: payload))
            } else {
                fileName = SmallFileKind.managedModel.fileName(for: targetObjectId)
                targetURL = managedModelsURL.appendingPathComponent(fileName, isDirectory: false)
                if DataAreaItems.status(of: targetURL) != .missing {
                    let existing = try readSubscriptionModel(at: targetURL).file
                    if !FilesManagedModelFile.isKnownProvider(existing.provider) {
                        throw MappedFileProviderError.unsupportedOperation("Subscription models from unknown providers cannot be modified")
                    }
                    finalFile = FilesManagedModelFile.updating(payload, modifiedMs: time(ofChangeTo: existing))
                } else {
                    finalFile = payload
                }
            }
            let finalData = try finalFile.encode()
            guard !FilesManagedModelFile.hasCredentialKeys(in: finalData) else {
                throw MappedFileProviderError.plaintextSecretsRejected
            }

            try DataAreaFiles.writeSmallFile(finalData, to: targetURL)

            return try entry(for: .subscriptionModel(fileName))
        }

        // MARK: - Local Models Implementation

        /// Empty when the folder is not there. Throws the reason when it is there but cannot be listed.
        private func listLocalModelChildren(relativePath rel: String?) throws -> [MappedFileProviderEntry] {
            let dirURL = rel.map { config.localModelsURL.appendingPathComponent($0, isDirectory: true) } ?? config.localModelsURL
            let names: [String]
            do {
                guard try Self.isFolder(dirURL) else { return [] }
                names = try FileManager.default.contentsOfDirectory(atPath: dirURL.path)
            } catch {
                let reason = FilesReason.dataUnreadable(FilesErrorCause(error))
                logOnce(reason)
                throw MappedFileProviderError.unavailable(reason)
            }
            return names.filter { !$0.hasPrefix(".") }.sorted().map { name in
                let childRel = rel.map { "\($0)/\(name)" } ?? name
                return makeLocalModelEntry(at: dirURL.appendingPathComponent(name), relativePath: childRel)
            }
        }

        private func makeLocalModelEntry(at url: URL, relativePath rel: String) -> MappedFileProviderEntry {
            let values = try? url.resourceValues(forKeys: SharedFilesFolder.resourceKeys)
            // By its name: a system that does not know the type yet would take it for a folder.
            let isModelPackage = (values?.isDirectory ?? false) && LocalModel.isPackageName(url.lastPathComponent)
            let isPackage = isModelPackage || (values?.isPackage ?? false)
            let isDirectory = (values?.isDirectory ?? false) && !isPackage
            let type: UTType = isDirectory ? .folder : (values?.contentType ?? UTType(filenameExtension: url.pathExtension) ?? .data)
            let manifest = isModelPackage ? Self.localModelManifest(in: url) : nil
            let childCount: Int? = if isDirectory {
                (try? FileManager.default.contentsOfDirectory(atPath: url.path))?.filter { !$0.hasPrefix(".") }.count
            } else {
                nil
            }
            let size = manifest?.size ?? Int64(values?.totalFileSize ?? values?.fileSize ?? 0)
            let id = MappedItemID.localModel(rel)
            var capabilities: NSFileProviderItemCapabilities = isDirectory
                ? [.allowsContentEnumerating, .allowsAddingSubItems, .allowsRenaming, .allowsReparenting, .allowsDeleting]
                : [.allowsReading, .allowsWriting, .allowsRenaming, .allowsReparenting, .allowsDeleting]
            if LocalModel.isPackageName(rel) { capabilities.remove(.allowsWriting) }
            return withUnsavedReasons([MappedFileProviderEntry(
                identifier: id.rawIdentifier,
                parentIdentifier: id.parent.rawIdentifier,
                name: url.lastPathComponent,
                isDirectory: isDirectory,
                typeIdentifier: isModelPackage ? MappedFileProviderContract.localModelUTTypeIdentifier : type.identifier,
                size: isDirectory ? 0 : size,
                creationDate: values?.creationDate,
                modificationDate: [values?.contentModificationDate, manifest?.modified].compactMap(\.self).max(),
                childCount: childCount,
                isDownloaded: nil,
                isDownloading: nil,
                capabilities: capabilities,
            )])[0]
        }

        /// What the manifest of a package says. A folder has no size of its own, and its date does not change with the settings.
        private static func localModelManifest(in package: URL) -> (size: Int64?, modified: Date?) {
            let url = package.appendingPathComponent("manifest/info.plist", isDirectory: false)
            let model = (try? Data(contentsOf: url)).flatMap { try? PropertyListDecoder().decode(LocalModel.self, from: $0) }
            return (model.map { Int64(clamping: $0.size) }, try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
        }

        private func materializeLocalModel(relativePath rel: String, to mirrorURL: URL) throws {
            let realURL = config.localModelsURL.appendingPathComponent(rel)
            guard FileManager.default.fileExists(atPath: realURL.path) else {
                throw SharedFilesError.noSuchItem(MappedItemID.localModel(rel).rawIdentifier)
            }
            try DataAreaFiles.reading(realURL) { coordinatedSource in
                let fm = FileManager.default
                let parentDir = mirrorURL.deletingLastPathComponent()
                try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)
                let staging = parentDir.appendingPathComponent(".stage-\(UUID().uuidString)")
                defer { try? fm.removeItem(at: staging) }
                try fm.copyItem(at: coordinatedSource, to: staging)
                try Self.replaceDirectoryOrFileAtomically(at: mirrorURL, with: staging)
            }
        }

        private func writeBackLocalModelChange(relativePath rel: String, mirrorURL: URL) throws {
            let realURL = config.localModelsURL.appendingPathComponent(rel)
            // FlowDown names the folder of a model after it at launch. A file from before that must not make a new folder with
            // the old name.
            guard FileManager.default.fileExists(atPath: realURL.deletingLastPathComponent().path) else {
                throw SharedFilesError.noSuchItem(MappedItemID.localModel(rel).rawIdentifier)
            }
            try DataAreaFiles.writing(realURL, options: .forReplacing) { coordinatedTarget in
                let fm = FileManager.default
                try fm.createDirectory(at: coordinatedTarget.deletingLastPathComponent(), withIntermediateDirectories: true)
                let staging = coordinatedTarget.deletingLastPathComponent().appendingPathComponent(".stage-\(UUID().uuidString)")
                defer { try? fm.removeItem(at: staging) }
                try fm.copyItem(at: mirrorURL, to: staging)
                try Self.replaceDirectoryOrFileAtomically(at: coordinatedTarget, with: staging)
            }
        }

        /// The folder something is put into. A package takes nothing.
        private func localModelFolderURL(_ rel: String?) throws -> URL {
            guard let rel else { return config.localModelsURL }
            guard !LocalModel.isPackageName(rel) else { throw SharedFilesError.notADirectory(MappedItemID.localModel(rel).rawIdentifier) }
            return config.localModelsURL.appendingPathComponent(rel, isDirectory: true)
        }

        private func createLocalModelDirectory(named name: String, in parentRel: String?) throws -> MappedFileProviderEntry {
            guard SharedFilesFolder.isValidName(name), !name.hasPrefix("."), !LocalModel.isPackageName(name) else {
                throw SharedFilesError.invalidName(name)
            }
            let parentURL = try localModelFolderURL(parentRel)
            try ensureNoLocalModelCollision(named: name, in: parentURL, parentRel: parentRel, excluding: nil)
            let destURL = parentURL.appendingPathComponent(name, isDirectory: true)
            try DataAreaFiles.writing(destURL) { coordinatedDest in
                try FileManager.default.createDirectory(at: coordinatedDest.deletingLastPathComponent(), withIntermediateDirectories: true)
                try FileManager.default.createDirectory(at: coordinatedDest, withIntermediateDirectories: false)
            }
            let childRel = parentRel.map { "\($0)/\(name)" } ?? name
            return makeLocalModelEntry(at: destURL, relativePath: childRel)
        }

        private static let importPrefix = "model-import-"

        /// Copies an extension that was ended in the middle of an import left behind. Nothing else can delete them.
        static func interruptedImports(in folder: URL = FileManager.default.temporaryDirectory) -> [URL] {
            ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
                .filter { $0.hasPrefix(importPrefix) }.map { folder.appendingPathComponent($0) }
        }

        private func importLocalModel(from sourceURL: URL, into parentRel: String?) throws -> MappedFileProviderEntry {
            let name = sourceURL.lastPathComponent
            guard SharedFilesFolder.isValidName(name), !name.hasPrefix(".") else {
                throw SharedFilesError.invalidName(name)
            }
            let parentURL = try localModelFolderURL(parentRel)
            try ensureNoLocalModelCollision(named: name, in: parentURL, parentRel: parentRel, excluding: nil)
            let destURL = parentURL.appendingPathComponent(name)
            try DataAreaFiles.reading(sourceURL, writing: destURL) { coordinatedSource, coordinatedDest in
                let fm = FileManager.default
                try fm.createDirectory(at: coordinatedDest.deletingLastPathComponent(), withIntermediateDirectories: true)
                // Gigabytes: a copy that is cut off must not look like a model.
                let staging = fm.temporaryDirectory.appendingPathComponent(Self.importPrefix + UUID().uuidString)
                defer { try? fm.removeItem(at: staging) }
                try fm.copyItem(at: coordinatedSource, to: staging)
                if LocalModel.isPackageName(name), LocalModel.hasSymbolicLinks(in: staging) {
                    throw MappedFileProviderError.invalidDocument("a model package with links")
                }
                try fm.moveItem(at: staging, to: coordinatedDest)
            }
            let childRel = parentRel.map { "\($0)/\(name)" } ?? name
            return makeLocalModelEntry(at: destURL, relativePath: childRel)
        }

        private func moveLocalModel(relativePath rel: String, toParent targetParentRel: String?, newName: String?) throws -> MappedFileProviderEntry {
            let sourceURL = config.localModelsURL.appendingPathComponent(rel)
            guard FileManager.default.fileExists(atPath: sourceURL.path) else {
                throw SharedFilesError.noSuchItem(MappedItemID.localModel(rel).rawIdentifier)
            }
            if let targetParentRel, targetParentRel == rel || targetParentRel.hasPrefix(rel + "/") {
                throw SharedFilesError.invalidDestination(MappedItemID.localModel(targetParentRel).rawIdentifier)
            }
            var targetName = newName ?? sourceURL.lastPathComponent
            let isModel = FileManager.default.fileExists(atPath: sourceURL.appendingPathComponent("manifest/info.plist").path)
            // Files may hide the extension from the person who renames.
            if isModel, LocalModel.isPackageName(rel), !LocalModel.isPackageName(targetName) { targetName += ".\(LocalModel.packageExtension)" }
            guard SharedFilesFolder.isValidName(targetName), !targetName.hasPrefix("."),
                  // Nobody could look into a plain folder with this ending any more.
                  isModel || LocalModel.isPackageName(rel) || !LocalModel.isPackageName(targetName)
            else {
                throw SharedFilesError.invalidName(targetName)
            }
            // FlowDown looks for models at the top only.
            if let targetParentRel, LocalModel.isPackageName(targetName), targetParentRel != parentRelativePath(of: rel) {
                throw MappedFileProviderError.protectedItem(MappedItemID.localModel(rel).rawIdentifier)
            }
            let destParentURL = try localModelFolderURL(targetParentRel)
            let destRel = targetParentRel.map { "\($0)/\(targetName)" } ?? targetName
            if destRel == rel {
                return makeLocalModelEntry(at: sourceURL, relativePath: rel)
            }
            try ensureNoLocalModelCollision(named: targetName, in: destParentURL, parentRel: targetParentRel, excluding: rel)
            let destURL = destParentURL.appendingPathComponent(targetName)

            if destRel.caseInsensitiveCompare(rel) == .orderedSame {
                try DataAreaFiles.writing(sourceURL, options: .forMoving) { coordinatedSource in
                    let fm = FileManager.default
                    let temp = coordinatedSource.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString)")
                    let finalURL = coordinatedSource.deletingLastPathComponent().appendingPathComponent(targetName)
                    try fm.moveItem(at: coordinatedSource, to: temp)
                    try fm.moveItem(at: temp, to: finalURL)
                }
            } else {
                try DataAreaFiles.move(sourceURL, to: destURL)
            }

            removeMirrorSlot(category: "lmodel", key: rel)
            return makeLocalModelEntry(at: destURL, relativePath: destRel)
        }

        private func deleteLocalModel(relativePath rel: String) throws {
            let targetURL = config.localModelsURL.appendingPathComponent(rel)
            guard FileManager.default.fileExists(atPath: targetURL.path) else {
                throw SharedFilesError.noSuchItem(MappedItemID.localModel(rel).rawIdentifier)
            }
            try DataAreaFiles.remove(targetURL)
            removeMirrorSlot(category: "lmodel", key: rel)
        }

        private func ensureNoLocalModelCollision(
            named name: String,
            in parentURL: URL,
            parentRel: String?,
            excluding existingRel: String?,
        ) throws {
            let siblings = (try? FileManager.default.contentsOfDirectory(atPath: parentURL.path)) ?? []
            if let clash = siblings.first(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) {
                let clashRel = parentRel.map { "\($0)/\(clash)" } ?? clash
                if clashRel != existingRel {
                    throw SharedFilesError.collision(existing: MappedItemID.localModel(clashRel).rawIdentifier)
                }
            }
        }

        // MARK: - Helpers

        private func ensureNoVirtualRootCollision(named name: String) throws {
            let names = virtualRootDisplayNames()
            for (kind, displayName) in names where displayName.caseInsensitiveCompare(name) == .orderedSame {
                throw SharedFilesError.collision(existing: kind.rawValue)
            }
        }

        private func parentRelativePath(of rel: String) -> String? {
            guard let slash = rel.lastIndex(of: "/") else { return nil }
            let parent = String(rel[..<slash])
            return parent.isEmpty ? nil : parent
        }

        private func removeSharedPlaceholder(for path: String) {
            guard let url = sharedFolder.url(for: path) else { return }
            try? FileManager.default.removeItem(at: NSFileProviderManager.placeholderURL(for: url))
        }

        /// Gives the file that was handed out the item's new name. Another app may have it open, so it is told of the move
        /// rather than losing the file. Its stamp goes: the next one to open it gets it with the new title.
        private func moveMirror(category: String, key: String, toName name: String) {
            let slot = mirrorSlotDirectory(category: category, key: key)
            let fm = FileManager.default
            let target = slot.appendingPathComponent(name, isDirectory: false)
            try? fm.removeItem(at: slot.appendingPathComponent(Self.mirrorStampSidecarName, isDirectory: false))
            for old in (try? fm.contentsOfDirectory(atPath: slot.path)) ?? [] where !old.hasPrefix(".") && old != name {
                let coordinator = NSFileCoordinator()
                var coordinationError: NSError?
                var moveError: Error?
                coordinator.coordinate(
                    writingItemAt: slot.appendingPathComponent(old, isDirectory: false), options: .forMoving,
                    writingItemAt: target, options: .forReplacing, error: &coordinationError,
                ) { from, to in
                    do {
                        coordinator.item(at: from, willMoveTo: to)
                        if fm.fileExists(atPath: to.path) { try fm.removeItem(at: to) }
                        try fm.moveItem(at: from, to: to)
                        coordinator.item(at: from, didMoveTo: to)
                    } catch { moveError = error }
                }
                if let error = coordinationError ?? moveError {
                    Self.logger.error("[FPMap] a file that is open elsewhere keeps its old name: \(FilesErrorCause(error).text, privacy: .public)")
                }
            }
        }

        private func removeMirrorSlot(category: String, key: String) {
            let hash = Self.sha256Hex(key)
            let slot = config.mirrorRootURL
                .appendingPathComponent(category, isDirectory: true)
                .appendingPathComponent(hash, isDirectory: true)
            try? FileManager.default.removeItem(at: slot)
            cache.withLock { _ = $0.mirrorIdBySlotKey.removeValue(forKey: "\(category)/\(hash)") }
        }

        private func postDarwinDidChangeNotification() {
            cache.withLock { $0.changeCount += 1 }
            config.onDarwinNotify?()
        }

        private static func stripExtension(_ name: String, ext: String) -> String {
            let suffix = "." + ext
            if name.lowercased().hasSuffix(suffix.lowercased()), name.count > suffix.count {
                return String(name.dropLast(suffix.count))
            }
            return name
        }

        static func sha256Hex(_ text: String) -> String {
            SHA256.hash(data: Data(text.utf8)).map { byte in
                let hex = String(byte, radix: 16)
                return byte < 16 ? "0" + hex : hex
            }.joined()
        }

        private static func replaceDirectoryOrFileAtomically(at destination: URL, with staging: URL) throws {
            let fm = FileManager.default
            if fm.fileExists(atPath: destination.path) {
                _ = try fm.replaceItemAt(destination, withItemAt: staging, backupItemName: nil, options: [])
            } else {
                try fm.moveItem(at: staging, to: destination)
            }
        }
    }

#endif
