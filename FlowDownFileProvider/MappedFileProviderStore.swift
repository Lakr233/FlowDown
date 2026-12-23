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
        static let iCloudContainerIdentifier = FileProviderBridgeContract.iCloudContainerIdentifier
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
    }

    struct ActiveAreaBridgeRecord: Codable, Equatable, Sendable {
        var version: Int
        var kind: String // "icloud" | "local"
        var isDebug: Bool
        var iCloudFolderName: String // "FlowDown" | "FlowDown-Debug"
        var updatedAtMs: Int64
        var language: String? // The language FlowDown runs in; absent in older states

        init(
            version: Int = 1,
            kind: String,
            isDebug: Bool,
            iCloudFolderName: String,
            updatedAtMs: Int64,
            language: String? = nil,
        ) {
            self.version = version
            self.kind = kind
            self.isDebug = isDebug
            self.iCloudFolderName = iCloudFolderName
            self.updatedAtMs = updatedAtMs
            self.language = language
        }
    }

    struct TitleBridgeEntry: Codable, Equatable, Sendable {
        var id: String
        var title: String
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
        case cloudModel(String) // <objectId>.fdmodel under Models/
        case localModel(String) // relativePath under Models.Local/

        static let convDirPrefix = "convdir:"
        static let convPkgPrefix = "convpkg:"
        static let cloudModelPrefix = "cmodel:"
        static let localModelPrefix = "lmodel:"

        var rawIdentifier: String {
            switch self {
            case let .local(path): path
            case let .virtualRoot(kind): kind.rawValue
            case let .conversationDir(rel): Self.convDirPrefix + rel
            case let .conversationPackage(rel): Self.convPkgPrefix + rel
            case let .cloudModel(name): Self.cloudModelPrefix + name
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
            case let .conversationDir(rel), let .conversationPackage(rel):
                if let slash = rel.lastIndex(of: "/") {
                    let parentRel = String(rel[..<slash])
                    if !parentRel.isEmpty { return .conversationDir(parentRel) }
                }
                return .virtualRoot(.conversations)
            case .cloudModel:
                return .virtualRoot(.cloudModels)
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
                guard isValidRelativePath(rel), rel.lowercased().hasSuffix(".\(ConversationFileFormat.packageExtension)") else {
                    return nil
                }
                return .conversationPackage(rel)
            }
            if raw.hasPrefix(cloudModelPrefix) {
                let fileName = String(raw.dropFirst(cloudModelPrefix.count))
                guard SmallFileKind.model.parseFileName(fileName) != nil else { return nil }
                return .cloudModel(fileName)
            }
            if raw.hasPrefix(localModelPrefix) {
                let rel = String(raw.dropFirst(localModelPrefix.count))
                return isValidRelativePath(rel) ? .localModel(rel) : nil
            }
            return nil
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

        var isRoot: Bool { identifier == SharedFilesFolder.rootIdentifier }

        var itemIdentifier: NSFileProviderItemIdentifier {
            SharedFilesIdentifiers.itemIdentifier(for: identifier)
        }

        var parentItemIdentifier: NSFileProviderItemIdentifier {
            SharedFilesIdentifiers.itemIdentifier(for: parentIdentifier)
        }

        var version: String {
            let dl = isDownloaded.map { $0 ? "1" : "0" } ?? "n"
            return "\(name)|\(contentVersionText)|\(childCount ?? -1)|\(dl)|\(capabilities.rawValue)"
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
                    let rhs = $0.modificationDate ?? .distantPast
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
    }

    // MARK: - Cloud Model Secret Guard (Fail-Closed)

    /// Self-contained secret guard for `.fdmodel` payloads (XML/binary PropertyList and JSON).
    /// Fails closed on any unparseable payload so credentials are never exposed through Files.
    ///
    /// Integration note: Once Slice 1 (`CloudModelSecretSanitizer.hasPlaintextSecrets`) is merged into `Storage`,
    /// this guard can delegate directly to `CloudModelSecretSanitizer.hasPlaintextSecrets(in:)`.
    enum MappedModelSecretGuard {
        private static let safeModelParamKeys: Set<String> = [
            "max_tokens", "max_completion_tokens", "max_output_tokens", "min_tokens",
            "budget_tokens", "thinking_budget_tokens", "token_limit", "stop_tokens",
            "maxtokens", "maxcompletiontokens", "maxoutputtokens", "mintokens",
            "budgettokens", "prompt_cache_key", "cache_key", "safety_identifier",
            "sort_key", "order_key", "api_version", "apiversion",
        ]

        private static let exactSecretKeys: Set<String> = [
            "key", "api_key", "apikey", "x_api_key", "access_key", "secret_key", "private_key",
            "signing_key", "session_key", "token", "api_token", "access_token", "refresh_token",
            "auth_token", "id_token", "session_token", "bearer_token", "secret", "client_secret",
            "app_secret", "password", "passwd", "pwd", "auth", "authorization", "bearer",
            "credential", "credentials", "cookie", "jwt", "sig", "signature", "pat",
        ]

        private static let secretSubstrings: [String] = [
            "api_key", "apikey", "secret", "password", "passwd", "authorization",
            "private_key", "access_key", "access_token", "auth_token", "refresh_token",
            "bearer", "credential", "x_api_key", "api_token", "session_token", "client_secret",
        ]

        private static let safeTokenPrefixes: Set<String> = [
            "max", "min", "budget", "stop", "input", "output", "prompt", "completion",
            "total", "cached", "reasoning", "thinking", "context", "target", "limit",
        ]

        private static let placeholderSentinels: Set<String> = [
            "redacted", "[redacted]", "placeholder", "your_api_key", "your-api-key",
            "your_key", "your-key", "your_token", "your-token", "changeme",
            "xxx", "xxxx", "***", "****", "none", "null", "empty",
        ]

        /// Returns `true` if `data` contains plaintext secrets OR cannot be parsed cleanly (fail-closed).
        /// Delegates directly to `Storage.CloudModelSecretSanitizer.hasPlaintextSecrets(in:)` as the single source of truth.
        static func hasPlaintextSecrets(in data: Data) -> Bool {
            CloudModelSecretSanitizer.hasPlaintextSecrets(in: data)
        }

        /// The secrets of a model file: what `CloudModelSecretSanitizer.sanitize` took out of it, and what its bytes have
        /// under other credential keys. Without the ones under 8 characters: a word like "none" is in many texts.
        static func secretValues(in data: Data, takenOut secret: ModelSecret?) -> Set<String> {
            var values: Set<String> = []
            func add(_ text: String) {
                // The key of "Bearer <key>" alone too.
                let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
                for value in [text.trimmingCharacters(in: .whitespacesAndNewlines)] + (words.count == 2 ? [words[1]] : []) {
                    for value in [value, value.removingPercentEncoding ?? value]
                        where value.count >= 8 && value != CloudModelSecretSanitizer.secretPlaceholder
                    {
                        values.insert(value)
                    }
                }
            }
            func addCredentials(in value: Any, underCredentialKey: Bool) {
                if let text = value as? String, underCredentialKey { add(text) }
                for (key, value) in value as? [String: Any] ?? [:] {
                    addCredentials(in: value, underCredentialKey: underCredentialKey || CloudModelSecretSanitizer.isCredentialKey(key))
                }
                for value in value as? [Any] ?? [] { addCredentials(in: value, underCredentialKey: underCredentialKey) }
            }

            if let secret {
                add(secret.token)
                for (name, value) in secret.headers where CloudModel.defaultHeaders[name] != value {
                    // The address of the server (`Host`, `Referer`) is no secret.
                    let address = value.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                    if !CloudModelSecretSanitizer.isCredentialKey(name), secret.boundEndpointOrigin?.contains(address) == true { continue }
                    add(value)
                }
                for userinfo in [secret.endpointUserinfo, secret.modelListEndpointUserinfo].compactMap(\.self) {
                    add(userinfo)
                    userinfo.split(separator: ":", maxSplits: 1).forEach { add(String($0)) }
                }
                for values in [secret.endpointQuerySecrets, secret.modelListEndpointQuerySecrets, secret.bodyFieldSecrets] {
                    values?.values.forEach(add)
                }
            }
            if let contents = contents(of: data) { addCredentials(in: contents, underCredentialKey: false) }
            return values
        }

        /// Whether one of `values` is somewhere in a string of `value`, also when that string is percent-encoded or JSON.
        static func contains(_ values: Set<String>, in value: Any) -> Bool {
            if let data = value as? Data {
                guard let contents = contents(of: data) else { return true }
                return contains(values, in: contents)
            }
            if let text = value as? String {
                for text in [text, text.removingPercentEncoding ?? text] where values.contains(where: { text.contains($0) }) { return true }
                guard let nested = try? JSONSerialization.jsonObject(with: Data(text.utf8)) else { return false }
                return contains(values, in: nested)
            }
            if let dict = value as? [String: Any] {
                return dict.contains { contains(values, in: $0.key) || contains(values, in: $0.value) }
            }
            return (value as? [Any])?.contains { contains(values, in: $0) } ?? false
        }

        private static func contents(of data: Data) -> Any? {
            (try? PropertyListSerialization.propertyList(from: data, format: nil)) ?? (try? JSONSerialization.jsonObject(with: data))
        }

        static func hasPlaintextSecrets(in dict: [String: Any]) -> Bool {
            // 1. Non-empty `token`
            if let rawToken = dict["token"], !(rawToken is NSNull) {
                guard let token = rawToken as? String else { return true }
                if !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return true
                }
            }

            // 2. Non-empty `headers`
            if let rawHeaders = dict["headers"], !(rawHeaders is NSNull) {
                if let headersDict = rawHeaders as? [String: Any] {
                    if !headersDict.isEmpty { return true }
                } else if let headersString = rawHeaders as? String {
                    if !headersString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
                } else {
                    return true
                }
            }

            // 3. URL userinfo & secret query params in `endpoint` / `model_list_endpoint`
            for urlKey in ["endpoint", "model_list_endpoint"] {
                if let rawValue = dict[urlKey], !(rawValue is NSNull) {
                    guard let urlString = rawValue as? String else { return true }
                    if urlContainsPlaintextSecret(urlString) {
                        return true
                    }
                }
            }

            // 4. Secret keys in `bodyFields` (JSON string or nested JSON object)
            if let rawBodyFields = dict["bodyFields"], !(rawBodyFields is NSNull) {
                if let bodyString = rawBodyFields as? String {
                    let trimmed = bodyString.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        guard let parsed = try? JSONSerialization.jsonObject(with: Data(trimmed.utf8), options: []) else {
                            // Fail closed when bodyFields is non-empty and unparseable JSON.
                            return true
                        }
                        if jsonValueContainsPlaintextSecret(parsed) {
                            return true
                        }
                    }
                } else if rawBodyFields is [String: Any] || rawBodyFields is [Any] {
                    if jsonValueContainsPlaintextSecret(rawBodyFields) {
                        return true
                    }
                } else {
                    return true
                }
            }

            return false
        }

        static func urlContainsPlaintextSecret(_ rawURL: String) -> Bool {
            let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return false }

            // Check raw authority for userinfo (`scheme://user[:pass]@host`) even when template variables prevent URLComponents parsing.
            if let schemeRange = trimmed.range(of: "://") {
                let afterScheme = trimmed[schemeRange.upperBound...]
                let authorityEnd = afterScheme.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? afterScheme.endIndex
                let authority = afterScheme[..<authorityEnd]
                if let atIdx = authority.lastIndex(of: "@") {
                    let userinfo = String(authority[..<atIdx])
                    if !userinfo.isEmpty {
                        let parts = userinfo.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
                        if parts.contains(where: { !$0.isEmpty && !isPlaceholder($0) }) {
                            return true
                        }
                    }
                }
            }

            if let components = URLComponents(string: trimmed) {
                if let user = components.user, !user.isEmpty, !isPlaceholder(user) { return true }
                if let password = components.password, !password.isEmpty, !isPlaceholder(password) { return true }
                if let queryItems = components.queryItems {
                    for item in queryItems where isSecretKey(item.name) {
                        if let value = item.value, !value.isEmpty, !isPlaceholder(value) {
                            return true
                        }
                    }
                }
            }

            // Fallback query parser for URLs containing unescaped template tokens like `$INFERENCE_ENDPOINT$`.
            if let qIdx = trimmed.firstIndex(of: "?") {
                let afterQ = trimmed[trimmed.index(after: qIdx)...]
                let queryPart = afterQ.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
                for pair in queryPart.split(separator: "&") {
                    let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                    guard kv.count == 2 else { continue }
                    let key = String(kv[0]).removingPercentEncoding ?? String(kv[0])
                    let val = String(kv[1]).removingPercentEncoding ?? String(kv[1])
                    if isSecretKey(key), !val.isEmpty, !isPlaceholder(val) {
                        return true
                    }
                }
            }

            return false
        }

        private static func jsonValueContainsPlaintextSecret(_ value: Any) -> Bool {
            if let dict = value as? [String: Any] {
                for (key, nested) in dict {
                    if isSecretKey(key) {
                        if isNonPlaceholderSecretValue(nested) {
                            return true
                        }
                    } else if jsonValueContainsPlaintextSecret(nested) {
                        return true
                    }
                }
                return false
            }
            if let array = value as? [Any] {
                return array.contains { jsonValueContainsPlaintextSecret($0) }
            }
            return false
        }

        private static func isNonPlaceholderSecretValue(_ value: Any) -> Bool {
            if value is NSNull { return false }
            if let str = value as? String {
                let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                return !trimmed.isEmpty && !isPlaceholder(trimmed)
            }
            if let dict = value as? [String: Any] {
                return !dict.isEmpty && dict.values.contains { isNonPlaceholderSecretValue($0) }
            }
            if let array = value as? [Any] {
                return !array.isEmpty && array.contains { isNonPlaceholderSecretValue($0) }
            }
            // Non-null numeric/bool value under an explicit secret key -> fail closed.
            return true
        }

        static func isSecretKey(_ rawKey: String) -> Bool {
            let trimmed = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return false }
            let normalized = trimmed.lowercased().replacingOccurrences(of: "-", with: "_").replacingOccurrences(of: ".", with: "_")
            if safeModelParamKeys.contains(normalized) { return false }
            if exactSecretKeys.contains(normalized) { return true }
            if secretSubstrings.contains(where: { normalized.contains($0) }) { return true }

            let words = splitIdentifierWords(trimmed)
            if words.contains("pwd") || words.contains("jwt") || words.contains("auth") || words.contains("cookie") {
                return true
            }
            if words.contains("token") {
                let isSafeTokenParam = words.contains(where: { safeTokenPrefixes.contains($0) })
                if !isSafeTokenParam { return true }
            }
            return false
        }

        private static func splitIdentifierWords(_ text: String) -> [String] {
            var words: [String] = []
            var current = ""
            var previousWasLower = false
            for ch in text {
                if ch == "_" || ch == "-" || ch == "." || ch.isWhitespace {
                    if !current.isEmpty {
                        words.append(current.lowercased())
                        current = ""
                    }
                    previousWasLower = false
                } else if ch.isUppercase, previousWasLower {
                    if !current.isEmpty {
                        words.append(current.lowercased())
                        current = ""
                    }
                    current.append(ch)
                    previousWasLower = false
                } else {
                    current.append(ch)
                    previousWasLower = ch.isLowercase
                }
            }
            if !current.isEmpty { words.append(current.lowercased()) }
            return words
        }

        static func isPlaceholder(_ rawValue: String) -> Bool {
            let s = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if s.isEmpty { return true }
            if s.hasPrefix("${"), s.hasSuffix("}"), s.count > 3 { return true }
            if s.hasPrefix("{{"), s.hasSuffix("}}"), s.count > 4 { return true }
            if s.hasPrefix("<"), s.hasSuffix(">"), s.count > 2 { return true }
            if s.hasPrefix("$"), s.hasSuffix("$"), s.count > 2 {
                let inner = s.dropFirst().dropLast()
                if inner.allSatisfy({ $0.isUppercase || $0.isNumber || $0 == "_" }) { return true }
            }
            if s.hasPrefix("$"), s.count > 1 {
                let inner = s.dropFirst()
                if inner.first?.isUppercase == true, inner.allSatisfy({ $0.isUppercase || $0.isNumber || $0 == "_" }) {
                    return true
                }
            }
            if placeholderSentinels.contains(s.lowercased()) { return true }
            return false
        }
    }

    // MARK: - Cloud Model Payload Codec (XML PropertyList primary + JSON fallback)

    private enum CloudModelPayloadCodec {
        enum Payload {
            case plist(CloudModelFile)
            case json([String: Any])

            var objectId: String {
                switch self {
                case let .plist(file): file.objectId
                case let .json(dict): (dict["objectId"] as? String) ?? ""
                }
            }

            var displayName: String {
                switch self {
                case let .plist(file):
                    let trimmed = file.name.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { return trimmed }
                    let modelId = file.model_identifier.trimmingCharacters(in: .whitespacesAndNewlines)
                    return modelId.isEmpty ? file.objectId : modelId
                case let .json(dict):
                    if let name = dict["name"] as? String, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        return name.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                    if let modelId = dict["model_identifier"] as? String, !modelId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        return modelId.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                    return objectId
                }
            }

            var creationDate: Date? {
                switch self {
                case let .plist(file): file.creation
                case let .json(dict): Self.parseDate(dict["creation"])
                }
            }

            var effectiveModifiedMs: Int64 {
                switch self {
                case let .plist(file):
                    return file.effectiveModifiedMs
                case let .json(dict):
                    if let ms = Self.parseInt64(dict["modifiedMs"]) { return ms }
                    if let date = Self.parseDate(dict["modified"]) { return ConversationTimestamp.milliseconds(of: date) }
                    if let date = Self.parseDate(dict["creation"]) { return ConversationTimestamp.milliseconds(of: date) }
                    return 0
                }
            }

            var modificationDate: Date? {
                let ms = effectiveModifiedMs
                return ms > 0 ? Date(timeIntervalSince1970: TimeInterval(ms) / 1000.0) : nil
            }

            private static func parseInt64(_ raw: Any?) -> Int64? {
                if let n = raw as? Int64 { return n }
                if let n = raw as? Int { return Int64(n) }
                if let n = raw as? NSNumber { return n.int64Value }
                return nil
            }

            private static func parseDate(_ raw: Any?) -> Date? {
                if let d = raw as? Date { return d }
                if let n = raw as? TimeInterval { return Date(timeIntervalSince1970: n) }
                if let str = raw as? String, let ms = ConversationTimestamp.milliseconds(of: str) {
                    return Date(timeIntervalSince1970: TimeInterval(ms) / 1000.0)
                }
                return nil
            }
        }

        static func decode(_ data: Data) throws -> Payload {
            if let modelFile = try? CloudModelFile.decode(from: data) {
                return .plist(modelFile)
            }
            if let dict = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any],
               let objectId = dict["objectId"] as? String,
               SmallFileKind.isValidObjectId(objectId)
            {
                return .json(dict)
            }
            throw MappedFileProviderError.invalidDocument("Unreadable .fdmodel payload")
        }

        static func encode(_ payload: Payload) throws -> Data {
            switch payload {
            case let .plist(file):
                return try file.encode()
            case let .json(dict):
                return try JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys, .withoutEscapingSlashes])
            }
        }

        static func updating(
            _ payload: Payload,
            objectId: String? = nil,
            name: String? = nil,
            minimumModifiedMs: Int64,
        ) -> Payload {
            switch payload {
            case var .plist(file):
                if let objectId { file.objectId = objectId }
                if let name { file.name = name }
                let nextMs = max(file.effectiveModifiedMs + 1, minimumModifiedMs)
                file.modifiedMs = nextMs
                file.modified = Date(timeIntervalSince1970: TimeInterval(nextMs) / 1000.0)
                return .plist(file)
            case var .json(dict):
                if let objectId { dict["objectId"] = objectId }
                if let name { dict["name"] = name }
                let existing = payload.effectiveModifiedMs
                let nextMs = max(existing + 1, minimumModifiedMs)
                dict["modifiedMs"] = nextMs
                return .json(dict)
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
        var iCloudContainerIdentifier: String
        var iCloudContainerProvider: @Sendable (String) -> URL?
        var startDownloading: @Sendable (URL) throws -> Void
        var darwinNotificationName: String
        var onDarwinNotify: (@Sendable () -> Void)?
        var now: @Sendable () -> Date
        var downloadTimeout: TimeInterval
        var downloadPollInterval: TimeInterval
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
                iCloudContainerIdentifier: MappedFileProviderContract.iCloudContainerIdentifier,
                iCloudContainerProvider: { identifier in
                    DataAreaItems.withoutMaterializing {
                        FileManager.default.url(forUbiquityContainerIdentifier: identifier)
                    }
                },
                startDownloading: { url in
                    try FileManager.default.startDownloadingUbiquitousItem(at: url)
                },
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
                downloadTimeout: 20,
                downloadPollInterval: 0.2,
                localizationProvider: {
                    Bundle.main.preferredLocalizations.first ?? Locale.preferredLanguages.first
                },
            )
        }
    }

    struct ResolvedDataArea: Equatable, Sendable {
        enum Root: Equatable, Sendable {
            case folder(URL)
            case unavailable(FilesReason)
        }

        let root: Root
        let isUbiquitous: Bool

        var rootURL: URL? {
            guard case let .folder(url) = root else { return nil }
            return url
        }

        var conversationsURL: URL? { rootURL?.appendingPathComponent(DataAreaLayout.conversations, isDirectory: true) }
        var modelsURL: URL? { rootURL?.appendingPathComponent(DataAreaLayout.models, isDirectory: true) }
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
    /// Keeps existing `SharedFilesFolder` items intact at the root while exposing three virtual folders:
    /// - `__fd_conversations__` (Conversations, `.fdconv` packages with human-readable titles)
    /// - `__fd_cloud_models__` (Cloud Models, secret-guarded `.fdmodel` files)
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
            var iCloudContainerURL: URL?
            var iCloudContainerCheckedAt: Date?
            var mirrorIdBySlotKey: [String: String] = [:]
            var registeredLocalStateRoots: Set<String> = []
        }

        private let cache = OSAllocatedUnfairLock(initialState: CacheState())
        /// For the whole process, which can have several stores one after the other.
        private static let loggedReasons = OSAllocatedUnfairLock<Set<String>>(initialState: [])

        init(config: MappedFileProviderConfig) {
            self.config = config
            sharedFolder = SharedFilesFolder(root: config.sharedFolderURL)
        }

        // MARK: Active Area Resolution

        /// Invalidates cached area resolution so the next call re-reads `active-area.json` immediately.
        func invalidateAreaCache() {
            cache.withLock { state in
                state.cachedArea = nil
                state.activeAreaMtime = nil
                state.activeAreaCheckedAt = nil
                state.iCloudContainerURL = nil
                state.iCloudContainerCheckedAt = nil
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
            let activeFileURL = config.activeAreaFileURL
            let fileMtime = (try? activeFileURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate

            if !forceRefresh {
                let hit = cache.withLock { state -> ResolvedDataArea? in
                    guard let cached = state.cachedArea,
                          let checkedAt = state.activeAreaCheckedAt,
                          now.timeIntervalSince(checkedAt) < 2.0,
                          state.activeAreaMtime == fileMtime
                    else { return nil }
                    return cached
                }
                if let hit { return hit }
            }

            let resolved: ResolvedDataArea
            do {
                let record = try publishedState()
                if record.kind.lowercased() == DataAreaKind.iCloud.rawValue {
                    let folderName = Self.sanitizedICloudFolderName(record.iCloudFolderName, isDebug: record.isDebug)
                    if let container = lookupICloudContainer(now: now, forceRefresh: forceRefresh) {
                        resolved = Self.area(at: container.appendingPathComponent(folderName, isDirectory: true), isUbiquitous: true)
                    } else {
                        resolved = ResolvedDataArea(root: .unavailable(.iCloudUnavailable), isUbiquitous: true)
                    }
                } else {
                    resolved = Self.area(at: config.localDataURL, isUbiquitous: false)
                }
            } catch CocoaError.fileReadNoSuchFile {
                // Nothing published yet: prefer LocalData if it holds anything; otherwise check the iCloud container.
                if hasLocalContent() {
                    resolved = ResolvedDataArea(root: .folder(config.localDataURL), isUbiquitous: false)
                } else if let existing = existingICloudArea(now: now, forceRefresh: forceRefresh) {
                    resolved = ResolvedDataArea(root: .folder(existing), isUbiquitous: true)
                } else {
                    resolved = ResolvedDataArea(root: .unavailable(.notOpenedYet), isUbiquitous: false)
                }
            } catch {
                // Published, but not readable. What is in LocalData may be left from before a switch to iCloud.
                resolved = ResolvedDataArea(root: .unavailable(.dataUnreadable(FilesErrorCause(error))), isUbiquitous: false)
            }

            if case let .unavailable(reason) = resolved.root { logOnce(reason) }
            if let conversationsURL = resolved.conversationsURL {
                registerLocalStateIfNeeded(forConversationsRoot: conversationsURL)
            }

            cache.withLock { state in
                state.cachedArea = resolved
                state.activeAreaMtime = fileMtime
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
            let conversations = config.localDataURL.appendingPathComponent(DataAreaLayout.conversations, isDirectory: true)
            let items = FileManager.default.enumerator(at: conversations, includingPropertiesForKeys: nil)
            while let item = items?.nextObject() as? URL {
                if item.pathExtension.lowercased() == ConversationFileFormat.packageExtension { return true }
            }
            return false
        }

        /// The data area in `folder`. Its root is always there once FlowDown opened it, so a missing one is not an empty one.
        private static func area(at folder: URL, isUbiquitous: Bool) -> ResolvedDataArea {
            do {
                guard try isFolder(folder) else { throw CocoaError(.fileReadNoSuchFile) }
                return ResolvedDataArea(root: .folder(folder), isUbiquitous: isUbiquitous)
            } catch {
                return ResolvedDataArea(root: .unavailable(reason(for: error, at: folder)), isUbiquitous: isUbiquitous)
            }
        }

        private static func reason(for error: Error, at folder: URL) -> FilesReason {
            let cause = FilesErrorCause(error)
            return cause.isNotDownloaded ? .folderNotDownloaded(folder) : .dataUnreadable(cause)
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
                let reason = Self.reason(for: error, at: folder)
                logOnce(reason)
                throw MappedFileProviderError.unavailable(reason)
            }
        }

        /// Logs a reason the first time it comes up, not on every look.
        private func logOnce(_ reason: FilesReason) {
            guard Self.loggedReasons.withLock({ $0.insert(reason.logText).inserted }) else { return }
            Self.logger.error("[FPMap] \(reason.logText, privacy: .public)")
        }

        private func existingICloudArea(now: Date, forceRefresh: Bool) -> URL? {
            guard let container = lookupICloudContainer(now: now, forceRefresh: forceRefresh) else { return nil }
            let defaultFolder = DataAreaLayout.iCloudFolderName(isDebug: DataAreaEnvironment.isDebugBuild)
            let candidates = defaultFolder == "FlowDown" ? ["FlowDown"] : [defaultFolder, "FlowDown"]
            return candidates
                .map { container.appendingPathComponent($0, isDirectory: true) }
                .first { FileManager.default.fileExists(atPath: $0.path) }
        }

        private func lookupICloudContainer(now: Date, forceRefresh: Bool) -> URL? {
            if !forceRefresh {
                let cached = cache.withLock { state -> (hit: Bool, url: URL?) in
                    guard let checkedAt = state.iCloudContainerCheckedAt else { return (false, nil) }
                    let ttl: TimeInterval = state.iCloudContainerURL != nil ? 30.0 : 5.0
                    guard now.timeIntervalSince(checkedAt) < ttl else { return (false, nil) }
                    return (true, state.iCloudContainerURL)
                }
                if cached.hit { return cached.url }
            }
            let url = DataAreaItems.withoutMaterializing {
                config.iCloudContainerProvider(config.iCloudContainerIdentifier)
            }
            cache.withLock { state in
                state.iCloudContainerURL = url
                state.iCloudContainerCheckedAt = now
            }
            return url
        }

        private static func sanitizedICloudFolderName(_ raw: String, isDebug: Bool) -> String {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.contains("/") || trimmed.contains("\\") || trimmed.hasPrefix(".") || trimmed == ".." {
                return DataAreaLayout.iCloudFolderName(isDebug: isDebug)
            }
            return trimmed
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
                area.conversationsURL.flatMap { countConversationFolderChildren(at: $0) }
            case .cloudModels:
                try? listCloudModelEntries(area: area).count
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
                        creationDate: values?.creationDate,
                        modificationDate: values?.contentModificationDate,
                        childCount: countConversationFolderChildren(at: dirURL),
                        isDownloaded: nil,
                        isDownloading: nil,
                        capabilities: [.allowsContentEnumerating, .allowsAddingSubItems],
                    )
                }

            case .conversationPackage:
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

            case let .localModel(rel):
                let url = config.localModelsURL.appendingPathComponent(rel)
                guard FileManager.default.fileExists(atPath: url.path) else {
                    throw SharedFilesError.noSuchItem(id.rawIdentifier)
                }
                return makeLocalModelEntry(at: url, relativePath: rel)
            }
        }

        /// What is in a folder the user opened. Asks iCloud for it when it is not downloaded, which `workingSet()` never does.
        func children(of containerIdentifier: NSFileProviderItemIdentifier) throws -> [MappedFileProviderEntry] {
            guard let id = MappedItemID.parse(containerIdentifier) else {
                throw SharedFilesError.noSuchItem(containerIdentifier.rawValue)
            }
            let area = resolveActiveArea(forceRefresh: true)
            do { return try children(of: id, area: area) } catch {
                if case let MappedFileProviderError.unavailable(.folderNotDownloaded(folder)) = error { try? config.startDownloading(folder) }
                throw error
            }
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
                case .localModels:
                    return try listLocalModelChildren(relativePath: nil)
                }

            case let .conversationDir(rel):
                let dirURL = try area.folder(DataAreaLayout.conversations).appendingPathComponent(rel, isDirectory: true)
                return try DataAreaItems.withoutMaterializing {
                    try requireFolder(dirURL, of: id)
                    return try listConversationDirectory(at: dirURL, relativeFolder: rel, area: area)
                }

            case .conversationPackage, .cloudModel:
                throw SharedFilesError.notADirectory(id.rawIdentifier)

            case let .localModel(rel):
                let dirURL = config.localModelsURL.appendingPathComponent(rel)
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: dirURL.path, isDirectory: &isDir) else {
                    throw SharedFilesError.noSuchItem(id.rawIdentifier)
                }
                guard isDir.boolValue else {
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
                let reason = Self.reason(for: error, at: url)
                logOnce(reason)
                throw MappedFileProviderError.unavailable(reason)
            }
        }

        /// Working-set enumeration (metadata-only, never triggers iCloud downloads). Never throws: what cannot be listed now
        /// is in `unlisted`.
        func workingSet() -> MappedWorkingSet {
            let area = resolveActiveArea(forceRefresh: true)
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
                    let kids = try children(of: folder, area: area)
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
                if case .conversationDir = MappedItemID.parse(identifier) { return true }
                return false
            }
        }

        /// Returns the real underlying directory URL to watch with `DispatchSourceFileSystemObject` when local on disk. While
        /// the data area cannot be used, that is the folder where FlowDown publishes its state.
        func watchableURL(for identifier: NSFileProviderItemIdentifier) -> URL? {
            guard let id = MappedItemID.parse(identifier) else { return nil }
            switch id {
            case .virtualRoot(.conversations), .virtualRoot(.cloudModels), .conversationDir, .conversationPackage, .cloudModel:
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
                case .localModels: return config.localModelsURL
                }
            case let .conversationDir(rel):
                return resolveActiveArea().conversationsURL?.appendingPathComponent(rel, isDirectory: true)
            case let .conversationPackage(rel):
                return resolveActiveArea().conversationsURL?.appendingPathComponent(rel, isDirectory: true)
            case let .cloudModel(fileName):
                return resolveActiveArea().modelsURL?.appendingPathComponent(fileName, isDirectory: false)
            case let .localModel(rel):
                return config.localModelsURL.appendingPathComponent(rel)
            }
        }

        // MARK: URL <-> Persistent Identifier Mapping (inside documentStorageURL/.fp-mirror)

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
                let fileName: String = (try? entry(for: id).name) ?? (rel as NSString).lastPathComponent
                rememberMirrorSlot(category: "conv", hash: hash, identifier: id.rawIdentifier, slotDirectory: slot, persistSidecar: false)
                return slot.appendingPathComponent(fileName, isDirectory: false)

            case let .cloudModel(fileName):
                let hash = Self.sha256Hex(fileName)
                let slot = mirrorSlotDirectory(category: "cmodel", key: fileName)
                let displayName: String = (try? entry(for: id).name) ?? fileName
                rememberMirrorSlot(category: "cmodel", hash: hash, identifier: id.rawIdentifier, slotDirectory: slot, persistSidecar: false)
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
                return parsed.itemIdentifier
            }
            let slotDir = config.mirrorRootURL
                .appendingPathComponent(category, isDirectory: true)
                .appendingPathComponent(hash, isDirectory: true)
            let sidecarURL = slotDir.appendingPathComponent(Self.mirrorIdSidecarName, isDirectory: false)
            if let raw = try? String(contentsOf: sidecarURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
               let parsed = MappedItemID.parse(raw: raw)
            {
                cache.withLock { $0.mirrorIdBySlotKey[slotKey] = raw }
                return parsed.itemIdentifier
            }
            // Cold-start fallback: scan active area items to match sha256(key) == hash.
            if let recovered = recoverIdentifierByHash(category: category, hash: hash) {
                cache.withLock { $0.mirrorIdBySlotKey[slotKey] = recovered.rawIdentifier }
                return recovered.itemIdentifier
            }
            return nil
        }

        private static let mirrorIdSidecarName = ".fp-id"
        private static let mirrorStampSidecarName = ".fp-stamp"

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
                let sidecarURL = slotDirectory.appendingPathComponent(Self.mirrorIdSidecarName, isDirectory: false)
                try Data(identifier.utf8).write(to: sidecarURL, options: .atomic)
            } catch {
                Self.logger.error("[FPMap] failed to write mirror id sidecar: \(error.localizedDescription, privacy: .public)")
            }
        }

        private func parseMirrorSlot(for url: URL) -> (category: String, hash: String)? {
            let mirrorComponents = SharedFilesFolder.normalizedComponents(of: config.mirrorRootURL)
            let targetComponents = SharedFilesFolder.normalizedComponents(of: url)
            guard targetComponents.count >= mirrorComponents.count + 3,
                  Array(targetComponents.prefix(mirrorComponents.count)) == mirrorComponents
            else {
                return nil
            }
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
            case "conv", "convdir":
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
                                if category == "conv", Self.sha256Hex(childRel) == hash {
                                    return .conversationPackage(childRel)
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
                rememberMirrorSlot(
                    category: category,
                    hash: hash,
                    identifier: identifier.rawValue,
                    slotDirectory: parentDir,
                    persistSidecar: true,
                )
            }
        }

        func startProvidingItem(at url: URL) throws {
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
            case let .cloudModel(fileName):
                try materializeCloudModel(fileName: fileName, to: url)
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
            case let .cloudModel(fileName):
                try writeBackCloudModelChange(fileName: fileName, mirrorURL: url)
                postDarwinDidChangeNotification()
                return [MappedRootKind.cloudModels.itemIdentifier, id.itemIdentifier]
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

            case .virtualRoot(.localModels):
                let entry = try importLocalModel(from: fileURL, into: nil)
                postDarwinDidChangeNotification()
                return (entry, [MappedRootKind.localModels.itemIdentifier])

            case let .localModel(parentRel):
                let entry = try importLocalModel(from: fileURL, into: parentRel)
                postDarwinDidChangeNotification()
                return (entry, [parentIdentifier])

            case .conversationPackage, .cloudModel:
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

            case .virtualRoot(.conversations), .virtualRoot(.cloudModels), .conversationDir:
                throw MappedFileProviderError.unsupportedOperation("Cannot create custom directories inside \(parentID.rawIdentifier)")

            case .conversationPackage, .cloudModel:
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

            case .virtualRoot, .conversationDir:
                throw MappedFileProviderError.protectedItem(id.rawIdentifier)

            case let .conversationPackage(rel):
                let updated = try renameConversation(relativePath: rel, toName: itemName)
                postDarwinDidChangeNotification()
                return (updated, [id.parent.itemIdentifier, id.itemIdentifier])

            case let .cloudModel(fileName):
                let updated = try renameCloudModel(fileName: fileName, toName: itemName)
                postDarwinDidChangeNotification()
                return (updated, [MappedRootKind.cloudModels.itemIdentifier, id.itemIdentifier])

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

            case let (.localModel(rel), .virtualRoot(.localModels)):
                let moved = try moveLocalModel(relativePath: rel, toParent: nil, newName: newName)
                postDarwinDidChangeNotification()
                return (moved, [id.parent.itemIdentifier, MappedRootKind.localModels.itemIdentifier])

            case let (.localModel(rel), .localModel(parentRel)):
                let moved = try moveLocalModel(relativePath: rel, toParent: parentRel, newName: newName)
                postDarwinDidChangeNotification()
                return (moved, [id.parent.itemIdentifier, parentIdentifier])

            case (.virtualRoot, _), (.conversationDir, _):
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

            case .virtualRoot, .conversationDir:
                throw MappedFileProviderError.protectedItem(id.rawIdentifier)

            case let .conversationPackage(rel):
                try deleteConversation(relativePath: rel)
                postDarwinDidChangeNotification()
                return [id.parent.itemIdentifier, MappedRootKind.conversations.itemIdentifier]

            case let .cloudModel(fileName):
                try deleteCloudModel(fileName: fileName)
                postDarwinDidChangeNotification()
                return [MappedRootKind.cloudModels.itemIdentifier]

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
            guard let data = try? Data(contentsOf: config.titlesFileURL) else { return nil }
            return try? JSONDecoder().decode(TitleBridgeFile.self, from: data)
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
                    try Self.replaceFileAtomically(at: actual, with: encoded)
                }
            } catch {
                Self.logger.error("[FPMap] failed updating titles.json cache: \(error.localizedDescription, privacy: .public)")
            }
        }

        /// Nil when the folder cannot be listed.
        private func countConversationFolderChildren(at dirURL: URL) -> Int? {
            DataAreaItems.withoutMaterializing {
                guard let items = try? items(in: dirURL) else { return nil }
                var count = 0
                for item in items {
                    if item.url.pathExtension.lowercased() == ConversationFileFormat.packageExtension {
                        if item.status == .notDownloaded || DataAreaItems.status(of: ConversationPackage.jsonlURL(package: item.url)) != .missing {
                            count += 1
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
                let items = try items(in: dirURL)
                guard !items.isEmpty else { return [] }

                let titles = readTitleBridge()?.entries ?? [:]
                let parentId = relativeFolder.map { MappedItemID.conversationDir($0).rawIdentifier }
                    ?? MappedRootKind.conversations.rawValue

                var dirEntries: [MappedFileProviderEntry] = []
                struct PkgCandidate {
                    let relPath: String
                    let url: URL
                    let isDownloaded: Bool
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
                        if effectiveStatus == .missing {
                            continue
                        }
                        let isLocallyDownloaded = (effectiveStatus == .downloaded)
                        let bridge = titles[childRel]

                        var resolvedId = bridge?.id.lowercased()
                        var resolvedTitle = bridge?.title
                        var creationMs = bridge?.creationMs
                        var modifiedMs = bridge?.modifiedMs

                        if isLocallyDownloaded, (resolvedTitle == nil || resolvedTitle?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true || resolvedId == nil) {
                            let scanned = lightweightScanConversationJSONL(at: jsonlURL)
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

                        let resourceSize: Int64
                        let jsonlMtime: Date?
                        let resourceCreation: Date?
                        if isLocallyDownloaded {
                            resourceSize = packageDiskSizeWithoutMaterializing(packageURL: item.url)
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
                            isDownloaded: isLocallyDownloaded,
                            title: resolvedTitle ?? "",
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
                            creationDate: values?.creationDate,
                            modificationDate: values?.contentModificationDate,
                            childCount: countConversationFolderChildren(at: item.url),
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
                        capabilities: [.allowsReading, .allowsWriting, .allowsRenaming, .allowsDeleting],
                    )
                }

                return dirEntries + pkgEntries
            }
        }

        private func lightweightScanConversationJSONL(at jsonlURL: URL) -> ConversationScanMeta {
            guard DataAreaItems.status(of: jsonlURL) == .downloaded,
                  let data = try? Data(contentsOf: jsonlURL, options: .mappedIfSafe)
            else {
                return ConversationScanMeta()
            }
            let parsed = ConversationFileContents.parse(data)
            let info = ConversationInfo(contents: parsed)
            let latestLineMs = parsed.lines.compactMap(\.timestampMilliseconds).max()
            return ConversationScanMeta(
                id: parsed.header?.id?.lowercased(),
                title: info.title,
                creationMs: parsed.header?.timestampMilliseconds,
                modifiedMs: latestLineMs ?? parsed.header?.timestampMilliseconds,
            )
        }

        private func packageDiskSizeWithoutMaterializing(packageURL: URL) -> Int64 {
            var total: Int64 = 0
            let jsonlURL = ConversationPackage.jsonlURL(package: packageURL)
            if let v = try? jsonlURL.resourceValues(forKeys: [.fileSizeKey]), let sz = v.fileSize {
                total += Int64(sz)
            }
            let attachmentsURL = packageURL.appendingPathComponent(ConversationFileFormat.attachmentsDirectoryName, isDirectory: true)
            for item in DataAreaItems.list(in: attachmentsURL) where !item.isDirectory && item.status == .downloaded {
                if let v = try? item.url.resourceValues(forKeys: [.fileSizeKey]), let sz = v.fileSize {
                    total += Int64(sz)
                }
            }
            return total
        }

        private func ensureConversationDownloaded(_ packageURL: URL, area: ResolvedDataArea) throws {
            let status = DataAreaItems.status(of: packageURL)
            if status == .missing {
                throw SharedFilesError.noSuchItem(packageURL.lastPathComponent)
            }
            guard area.isUbiquitous else { return }

            let deadline = config.now().addingTimeInterval(config.downloadTimeout)
            if status == .notDownloaded {
                try? config.startDownloading(packageURL)
                try waitUntilDownloaded(packageURL, deadline: deadline)
            }

            let jsonlURL = ConversationPackage.jsonlURL(package: packageURL)
            if DataAreaItems.status(of: jsonlURL) == .notDownloaded {
                try? config.startDownloading(jsonlURL)
                try waitUntilDownloaded(jsonlURL, deadline: deadline)
            }

            let attachmentsURL = packageURL.appendingPathComponent(ConversationFileFormat.attachmentsDirectoryName, isDirectory: true)
            let evictedAttachments = DataAreaItems.withoutMaterializing {
                DataAreaItems.list(in: attachmentsURL).filter { !$0.isDirectory && $0.status == .notDownloaded }
            }
            for item in evictedAttachments {
                try? config.startDownloading(item.url)
            }
            for item in evictedAttachments {
                try waitUntilDownloaded(item.url, deadline: deadline)
            }
        }

        private func ensureSingleFileDownloaded(_ fileURL: URL, area: ResolvedDataArea) throws {
            let status = DataAreaItems.status(of: fileURL)
            if status == .missing {
                throw SharedFilesError.noSuchItem(fileURL.lastPathComponent)
            }
            guard area.isUbiquitous, status == .notDownloaded else { return }
            let deadline = config.now().addingTimeInterval(config.downloadTimeout)
            try? config.startDownloading(fileURL)
            try waitUntilDownloaded(fileURL, deadline: deadline)
        }

        private func waitUntilDownloaded(_ url: URL, deadline: Date) throws {
            while DataAreaItems.status(of: url) == .notDownloaded {
                if config.now() >= deadline {
                    throw MappedFileProviderError.serverUnreachable("Timed out downloading \(url.lastPathComponent)")
                }
                if config.downloadPollInterval > 0 {
                    Thread.sleep(forTimeInterval: min(config.downloadPollInterval, max(0.01, deadline.timeIntervalSince(config.now()))))
                }
            }
            if DataAreaItems.status(of: url) == .missing {
                throw SharedFilesError.noSuchItem(url.lastPathComponent)
            }
        }

        private func materializeConversation(relativePath rel: String, to mirrorURL: URL) throws {
            let area = resolveActiveArea()
            let convRoot = try area.folder(DataAreaLayout.conversations)
            let realPackageURL = convRoot.appendingPathComponent(rel, isDirectory: true)
            try ensureConversationDownloaded(realPackageURL, area: area)

            let currentStamp = packageStamp(for: realPackageURL)
            let stampURL = mirrorURL.deletingLastPathComponent().appendingPathComponent(Self.mirrorStampSidecarName, isDirectory: false)
            if FileManager.default.fileExists(atPath: mirrorURL.path),
               let existingStamp = try? String(contentsOf: stampURL, encoding: .utf8),
               existingStamp == currentStamp
            {
                return
            }

            try DataAreaFiles.reading(realPackageURL) { coordinatedSource in
                let fm = FileManager.default
                let parentDir = mirrorURL.deletingLastPathComponent()
                try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)
                let staging = parentDir.appendingPathComponent(".stage-\(UUID().uuidString).fdconv", isDirectory: true)
                defer { try? fm.removeItem(at: staging) }
                try fm.copyItem(at: coordinatedSource, to: staging)
                try Self.replaceDirectoryOrFileAtomically(at: mirrorURL, with: staging)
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
                return "\(jSize)|\(String(format: "%.6f", jTime))|\(attCount)"
            }
        }

        private func writeBackConversationChange(relativePath rel: String, mirrorURL: URL) throws {
            let area = resolveActiveArea()
            let convRoot = try area.folder(DataAreaLayout.conversations)
            let realPackageURL = convRoot.appendingPathComponent(rel, isDirectory: true)
            let mirrorJsonlURL = ConversationPackage.jsonlURL(package: mirrorURL)
            guard FileManager.default.fileExists(atPath: mirrorJsonlURL.path) else {
                throw MappedFileProviderError.invalidDocument("Edited .fdconv package is missing conversation.jsonl")
            }
            let editedData = try Data(contentsOf: mirrorJsonlURL)
            let parsedEdited = ConversationFileContents.parse(editedData)
            guard let editedHeaderId = parsedEdited.header?.id?.lowercased(),
                  !editedHeaderId.isEmpty,
                  parsedEdited.skippedLineNumbers.isEmpty
            else {
                throw MappedFileProviderError.invalidDocument("Edited conversation.jsonl is malformed or missing header")
            }

            try ensureConversationDownloaded(realPackageURL, area: area)

            var mergedResult: ConversationMerge.Result?
            try DataAreaFiles.writing(realPackageURL, options: .forMerging) { coordinatedReal in
                let realJsonlURL = ConversationPackage.jsonlURL(package: coordinatedReal)
                let fm = FileManager.default
                let output: ConversationMerge.Result
                if fm.fileExists(atPath: realJsonlURL.path) {
                    let realData = try Data(contentsOf: realJsonlURL)
                    let parsedReal = ConversationFileContents.parse(realData)
                    if let realHeaderId = parsedReal.header?.id?.lowercased(), realHeaderId != editedHeaderId {
                        throw ConversationMerge.MergeError.headerMismatch([realHeaderId, editedHeaderId].sorted())
                    }
                    output = try ConversationMerge.merge([realData, editedData])
                } else {
                    output = try ConversationMerge.merge([editedData])
                }

                // Copy any newly added attachment files from mirror into real attachments/
                let mirrorAttachments = mirrorURL.appendingPathComponent(ConversationFileFormat.attachmentsDirectoryName, isDirectory: true)
                let realAttachments = coordinatedReal.appendingPathComponent(ConversationFileFormat.attachmentsDirectoryName, isDirectory: true)
                if fm.fileExists(atPath: mirrorAttachments.path) {
                    let names = (try? fm.contentsOfDirectory(atPath: mirrorAttachments.path)) ?? []
                    if !names.filter({ !$0.hasPrefix(".") }).isEmpty {
                        try fm.createDirectory(at: realAttachments, withIntermediateDirectories: true)
                    }
                    for name in names where !name.hasPrefix(".") {
                        let dst = realAttachments.appendingPathComponent(name, isDirectory: false)
                        if !fm.fileExists(atPath: dst.path) {
                            try fm.copyItem(at: mirrorAttachments.appendingPathComponent(name, isDirectory: false), to: dst)
                        }
                    }
                }

                try Self.replaceFileAtomically(at: realJsonlURL, with: output.data)
                mergedResult = output
            }

            if let mergedResult {
                // Keep mirror synced with merged output and refresh stamp.
                try? mergedResult.data.write(to: mirrorJsonlURL, options: .atomic)
                let stamp = packageStamp(for: realPackageURL)
                let stampURL = mirrorURL.deletingLastPathComponent().appendingPathComponent(Self.mirrorStampSidecarName, isDirectory: false)
                try? Data(stamp.utf8).write(to: stampURL, options: .atomic)

                let updatedInfo = ConversationInfo(contents: mergedResult.contents)
                let nowMs = ConversationTimestamp.milliseconds(of: config.now())
                let creationMs = mergedResult.contents.header?.timestampMilliseconds
                    ?? ConversationPackage.creationMilliseconds(fromRelativePath: rel)
                    ?? nowMs
                updateTitleBridge { entries in
                    let existing = entries[rel]
                    entries[rel] = TitleBridgeEntry(
                        id: editedHeaderId,
                        title: updatedInfo.title ?? existing?.title ?? "",
                        creationMs: existing?.creationMs ?? creationMs,
                        modifiedMs: max(existing?.modifiedMs ?? 0, nowMs),
                    )
                }
            }
        }

        private func renameConversation(relativePath rel: String, toName rawName: String) throws -> MappedFileProviderEntry {
            let area = resolveActiveArea()
            let convRoot = try area.folder(DataAreaLayout.conversations)
            let strippedTitle = Self.stripExtension(rawName, ext: ConversationFileFormat.packageExtension)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !strippedTitle.isEmpty, !strippedTitle.contains("/"), !strippedTitle.contains("\0") else {
                throw SharedFilesError.invalidName(rawName)
            }

            let realPackageURL = convRoot.appendingPathComponent(rel, isDirectory: true)
            try ensureConversationDownloaded(realPackageURL, area: area)

            let jsonlURL = ConversationPackage.jsonlURL(package: realPackageURL)
            let nowMs = ConversationTimestamp.milliseconds(of: config.now())
            var resolvedConversationId: String?
            var resolvedCreationMs: Int64?

            try DataAreaFiles.writing(jsonlURL) { coordinatedJsonl in
                let data = try Data(contentsOf: coordinatedJsonl)
                let parsed = ConversationFileContents.parse(data)
                guard let headerId = parsed.header?.id?.lowercased(), !headerId.isEmpty else {
                    throw MappedFileProviderError.invalidDocument("Conversation package has no session header")
                }
                resolvedConversationId = headerId
                resolvedCreationMs = parsed.header?.timestampMilliseconds
                let tree = ConversationTree(contents: parsed)
                let parentId = tree.activeLeafId
                let latestMs = ([parsed.header?.timestampMilliseconds].compactMap { $0 } + parsed.lines.compactMap(\.timestampMilliseconds)).max()
                let parentMs = parentId.flatMap { tree.line(id: $0)?.timestampMilliseconds }
                var nextMs = nowMs
                if let latestMs { nextMs = max(nextMs, latestMs + 1) }
                if let parentMs { nextMs = max(nextMs, parentMs + 1) }

                let entry = ConversationEntry(
                    id: FDConvStore.newId(),
                    parentId: parentId,
                    timestamp: ConversationTimestamp.string(milliseconds: nextMs),
                    body: .sessionInfo(name: strippedTitle),
                )
                try ConversationFileWriter.append(entry, toFileAt: coordinatedJsonl)
                let handle = try FileHandle(forUpdating: coordinatedJsonl)
                defer { try? handle.close() }
                try handle.synchronize()
            }

            if let convId = resolvedConversationId {
                updateTitleBridge { entries in
                    let existing = entries[rel]
                    entries[rel] = TitleBridgeEntry(
                        id: convId,
                        title: strippedTitle,
                        creationMs: existing?.creationMs ?? resolvedCreationMs ?? ConversationPackage.creationMilliseconds(fromRelativePath: rel) ?? nowMs,
                        modifiedMs: max(existing?.modifiedMs ?? 0, nowMs),
                    )
                }
            }

            // Clear stale mirror files under this slot so next materialization uses the new filename.
            removeMirrorSlot(category: "conv", key: rel)

            return try entry(for: .conversationPackage(rel))
        }

        private func deleteConversation(relativePath rel: String) throws {
            let area = resolveActiveArea()
            let convRoot = try area.folder(DataAreaLayout.conversations)
            registerLocalStateIfNeeded(forConversationsRoot: convRoot)
            let realPackageURL = convRoot.appendingPathComponent(rel, isDirectory: true)
            let status = DataAreaItems.status(of: realPackageURL)
            guard status != .missing else {
                throw SharedFilesError.noSuchItem(MappedItemID.conversationPackage(rel).rawIdentifier)
            }

            var conversationId: String? = readTitleBridge()?.entries[rel]?.id.lowercased()
            if conversationId.map({ !ConversationDeletion.isValidMarkerConversationId($0) }) ?? true {
                if status == .downloaded, DataAreaItems.status(of: ConversationPackage.jsonlURL(package: realPackageURL)) == .downloaded {
                    conversationId = FDConvStore.conversationId(ofPackage: realPackageURL)?.lowercased()
                } else if area.isUbiquitous {
                    try ensureConversationDownloaded(realPackageURL, area: area)
                    conversationId = FDConvStore.conversationId(ofPackage: realPackageURL)?.lowercased()
                }
            }

            let nowMs = ConversationTimestamp.milliseconds(of: config.now())
            guard let resolvedId = conversationId, ConversationDeletion.isValidMarkerConversationId(resolvedId) else {
                throw MappedFileProviderError.invalidDocument("Cannot determine valid conversation ID for deletion")
            }

            // 1. Write Deleted/<id> marker FIRST (coordinated).
            let markerURL = ConversationDeletion.markerURL(root: convRoot, conversationId: resolvedId)
            try ConversationDeletion.writeMarker(at: markerURL, deletedAt: nowMs)

            // 2. Remove real .fdconv package via NSFileCoordinator (only if downloaded).
            if FDConvStore.packageStatus(of: realPackageURL) == .downloaded || DataAreaItems.status(of: realPackageURL) == .downloaded {
                try DataAreaFiles.remove(realPackageURL)
            }

            // 3. Remove mirror cache and titles.json entry.
            removeMirrorSlot(category: "conv", key: rel)
            updateTitleBridge { entries in
                entries.removeValue(forKey: rel)
            }
        }

        private func importConversation(from sourceURL: URL) throws -> (entry: MappedFileProviderEntry, changedContainers: [NSFileProviderItemIdentifier]) {
            let area = resolveActiveArea()
            let convRoot = try area.folder(DataAreaLayout.conversations)
            registerLocalStateIfNeeded(forConversationsRoot: convRoot)

            // Coordinated read of source package (jsonl + attachments).
            let (sourceJsonl, sourceAttachments): (Data, [String: Data]) = try DataAreaFiles.reading(sourceURL) { coordinatedSource in
                let jsonlURL = ConversationPackage.jsonlURL(package: coordinatedSource)
                guard FileManager.default.fileExists(atPath: jsonlURL.path) else {
                    throw MappedFileProviderError.invalidDocument("Imported .fdconv is missing conversation.jsonl")
                }
                return try ConversationPackage.read(package: coordinatedSource)
            }

            let parsed = ConversationFileContents.parse(sourceJsonl)
            guard let header = parsed.headerValue(),
                  ConversationDeletion.isValidMarkerConversationId(header.id),
                  parsed.skippedLineNumbers.isEmpty
            else {
                throw MappedFileProviderError.invalidDocument("Imported conversation.jsonl is corrupt or lacks a valid session header")
            }

            let sourceId = header.id.lowercased()
            let nowMs = ConversationTimestamp.milliseconds(of: config.now())
            let creationMs = ConversationTimestamp.milliseconds(of: header.timestamp) ?? nowMs

            // Check Deleted/<sourceId> marker.
            let markerURL = ConversationDeletion.markerURL(root: convRoot, conversationId: sourceId)
            var marker = ConversationDeletion.marker(at: markerURL)
            if marker == .notDownloaded {
                try ensureSingleFileDownloaded(markerURL, area: area)
                marker = ConversationDeletion.marker(at: markerURL)
            }

            let finalConversationId: String
            let finalJsonlData: Data
            let targetPackageURL: URL

            if case let .deletedAt(deletedAtMs)? = marker {
                // Restore under deterministic new conversation ID derived from SHA256("restore:" + oldId + ":" + deletedAtMs).
                let restoredId = Self.deterministicRestoredConversationId(oldId: sourceId, deletedAtMs: deletedAtMs)
                let rewritten = Self.rewriteConversationContents(parsed, newConversationId: restoredId)
                finalConversationId = restoredId
                finalJsonlData = rewritten.serialized()
                targetPackageURL = ConversationPackage.packageURL(root: convRoot, conversationId: restoredId, creationMilliseconds: creationMs)
            } else {
                finalConversationId = sourceId
                finalJsonlData = sourceJsonl
                let existing = DataAreaItems.withoutMaterializing {
                    FDConvStore.existingPackage(conversationId: sourceId, root: convRoot)
                }
                if let existing {
                    try ensureConversationDownloaded(existing, area: area)
                    targetPackageURL = existing
                } else {
                    targetPackageURL = ConversationPackage.packageURL(root: convRoot, conversationId: sourceId, creationMilliseconds: creationMs)
                }
            }

            try DataAreaFiles.writing(targetPackageURL, options: .forMerging) { coordinatedTarget in
                try ConversationPackage.write(jsonl: finalJsonlData, attachments: sourceAttachments, to: coordinatedTarget)
            }

            guard let relPath = FDConvStore.relativePath(ofPackage: targetPackageURL, root: convRoot) else {
                throw MappedFileProviderError.invalidDocument("Failed to compute relative path for imported conversation")
            }

            let finalInfo = ConversationInfo(contents: ConversationFileContents.parse(finalJsonlData))
            updateTitleBridge { entries in
                entries[relPath] = TitleBridgeEntry(
                    id: finalConversationId,
                    title: finalInfo.title ?? "",
                    creationMs: creationMs,
                    modifiedMs: nowMs,
                )
            }

            let itemEntry = try entry(for: .conversationPackage(relPath))
            let pkgID = MappedItemID.conversationPackage(relPath)
            var containers: [NSFileProviderItemIdentifier] = [MappedRootKind.conversations.itemIdentifier, pkgID.parent.itemIdentifier]
            if case .conversationDir = pkgID.parent.parent {
                containers.append(pkgID.parent.parent.itemIdentifier)
            }
            return (itemEntry, containers)
        }

        /// Deterministic restore UUID matching Ato 6238:
        /// `SHA256("restore:" + oldId.lowercased() + ":" + String(deletedAtMs))` formatted as lowercase UUID.
        static func deterministicRestoredConversationId(oldId: String, deletedAtMs: Int64) -> String {
            deterministicUUID(seed: "restore:\(oldId.lowercased()):\(deletedAtMs)")
        }

        private static func deterministicUUID(seed: String) -> String {
            var bytes = Array(SHA256.hash(data: Data(seed.utf8)).prefix(16))
            bytes[6] = (bytes[6] & 0x0F) | 0x50
            bytes[8] = (bytes[8] & 0x3F) | 0x80
            let uuid = UUID(uuid: (
                bytes[0], bytes[1], bytes[2], bytes[3],
                bytes[4], bytes[5], bytes[6], bytes[7],
                bytes[8], bytes[9], bytes[10], bytes[11],
                bytes[12], bytes[13], bytes[14], bytes[15],
            ))
            return uuid.uuidString.lowercased()
        }

        private static func rewriteConversationContents(
            _ contents: ConversationFileContents,
            newConversationId: String,
        ) -> ConversationFileContents {
            var newHeader: ConversationLine?
            if let oldHeader = contents.header, var fields = oldHeader.json.objectValue {
                fields["id"] = .string(newConversationId)
                newHeader = ConversationLine(json: .object(fields))
            }

            var idMap: [String: String] = [:]
            for line in contents.lines {
                guard let oldId = line.id else { continue }
                idMap[oldId] = deterministicUUID(seed: "restore-entry:\(newConversationId):\(oldId.lowercased())")
            }

            let rewrittenLines: [ConversationLine] = contents.lines.map { line in
                guard var fields = line.json.objectValue else { return line }
                if let oldId = fields["id"]?.stringValue, let mapped = idMap[oldId] {
                    fields["id"] = .string(mapped)
                }
                if let oldParent = fields["parentId"]?.stringValue, let mapped = idMap[oldParent] {
                    fields["parentId"] = .string(mapped)
                }
                if let oldTarget = fields["targetId"]?.stringValue, let mapped = idMap[oldTarget] {
                    fields["targetId"] = .string(mapped)
                }
                if let oldFrom = fields["fromId"]?.stringValue, let mapped = idMap[oldFrom] {
                    fields["fromId"] = .string(mapped)
                }
                if let oldKept = fields["firstKeptEntryId"]?.stringValue, let mapped = idMap[oldKept] {
                    fields["firstKeptEntryId"] = .string(mapped)
                }
                if var fd = fields["fd"]?.objectValue,
                   let oldErasedBy = fd["erasedBy"]?.stringValue,
                   let mapped = idMap[oldErasedBy]
                {
                    fd["erasedBy"] = .string(mapped)
                    fields["fd"] = .object(fd)
                }
                if var message = fields["message"]?.objectValue,
                   var mfd = message["fd"]?.objectValue,
                   let oldVersionOf = mfd["versionOf"]?.stringValue,
                   let mapped = idMap[oldVersionOf]
                {
                    mfd["versionOf"] = .string(mapped)
                    message["fd"] = .object(mfd)
                    fields["message"] = .object(message)
                }
                return ConversationLine(json: .object(fields))
            }

            return ConversationFileContents(header: newHeader, lines: rewrittenLines)
        }

        // MARK: - Cloud Models Implementation

        /// A model file, as far as Files may have it.
        private enum CloudModelFileContents {
            /// `data` is what Files gets. `isCleaned`: a key was taken out of it, so it must never be written back.
            case usable(CloudModelPayloadCodec.Payload, data: Data, isCleaned: Bool)
            /// `name`: the model's name, when it is known and does not contain the key.
            case unusable(FilesReason, CloudModelPayloadCodec.Payload?, name: String?)
        }

        /// `.usable` only with bytes that hold no key.
        private static func contents(ofModelData data: Data) -> CloudModelFileContents {
            guard let payload = try? CloudModelPayloadCodec.decode(data) else { return .unusable(.modelDamaged, nil, name: nil) }
            guard MappedModelSecretGuard.hasPlaintextSecrets(in: data) else {
                return .usable(payload, data: data, isCleaned: false)
            }
            let file: CloudModelFile? = switch payload {
            case let .plist(file): file
            case .json: try? JSONDecoder().decode(CloudModelFile.self, from: data)
            }
            guard let file else { return .unusable(.modelKeepsKey, payload, name: nil) }
            let sanitized = CloudModelSecretSanitizer.sanitize(file, isInAppEdit: true)
            // Taking the key out of its field leaves it in the name, the comment, a URL's path or the middle of a text.
            let secrets = MappedModelSecretGuard.secretValues(in: data, takenOut: sanitized.secret)
            guard let cleaned = try? sanitized.file.encode(),
                  !MappedModelSecretGuard.hasPlaintextSecrets(in: cleaned),
                  !MappedModelSecretGuard.contains(secrets, in: cleaned)
            else {
                let name = payload.displayName
                return .unusable(.modelKeepsKey, payload, name: MappedModelSecretGuard.contains(secrets, in: name) ? nil : name)
            }
            return .usable(payload, data: cleaned, isCleaned: true)
        }

        /// Reads a model file. Throws the reason when nothing of it may be handed out.
        private func readCloudModel(at url: URL) throws -> (payload: CloudModelPayloadCodec.Payload, data: Data, isCleaned: Bool) {
            let contents: CloudModelFileContents
            do {
                contents = try Self.contents(ofModelData: DataAreaFiles.reading(url, config.readModelFile))
            } catch {
                contents = .unusable(.modelUnreadable(FilesErrorCause(error)), nil, name: nil)
            }
            switch contents {
            case let .usable(payload, data, isCleaned):
                return (payload, data, isCleaned)
            case let .unusable(reason, _, _):
                logOnce(reason)
                throw MappedFileProviderError.unavailable(reason)
            }
        }

        /// A model file's own contents, for changing it. Throws the reason when it still holds a key too: what Files has is a
        /// copy without it, and writing that back would lose the key.
        private func readChangeableCloudModel(at url: URL) throws -> CloudModelPayloadCodec.Payload {
            let model = try readCloudModel(at: url)
            guard !model.isCleaned else { throw MappedFileProviderError.unavailable(.modelKeepsKey) }
            return model.payload
        }

        /// Every model that is not deleted. One that cannot be handed out is listed too, and opening it tells why.
        private func listCloudModelEntries(area: ResolvedDataArea) throws -> [MappedFileProviderEntry] {
            let modelsURL = try area.folder(DataAreaLayout.models)
            let deletedURL = try area.folder(DataAreaLayout.deleted)
            return try DataAreaItems.withoutMaterializing {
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

                for item in try items(in: modelsURL) where !item.isDirectory {
                    guard let objectId = SmallFileKind.model.parseFileName(item.name) else { continue }
                    guard !deletedIds.contains(objectId.lowercased()) else { continue }

                    var candidate = ModelCandidate(fileName: item.name, objectId: objectId, displayName: objectId)
                    defer { candidates.append(candidate) }
                    var data: Data?
                    var failure: FilesErrorCause?
                    if item.status == .downloaded, !item.isPlaceholder {
                        do { data = try config.readModelFile(item.url) } catch { failure = FilesErrorCause(error) }
                    }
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

                    let payload: CloudModelPayloadCodec.Payload?
                    switch Self.contents(ofModelData: data) {
                    case let .usable(usable, contents, isCleaned):
                        payload = usable
                        candidate.displayName = usable.displayName
                        candidate.size = Int64(contents.count)
                        if !isCleaned { candidate.capabilities.formUnion([.allowsWriting, .allowsRenaming]) }
                    case let .unusable(reason, known, name):
                        payload = known
                        if let name { candidate.displayName = name }
                        candidate.size = Int64(data.count)
                        logOnce(reason)
                    }

                    candidate.creationDate = payload?.creationDate ?? values?.creationDate
                    candidate.modificationDate = [payload?.modificationDate, values?.contentModificationDate].compactMap(\.self).max()
                    if let payload, !payload.objectId.isEmpty { candidate.objectId = payload.objectId }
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

                return candidates.map { model in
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
                }
            }
        }

        /// Puts what Files may have of a model file at `mirrorURL`. When that is nothing, no earlier copy stays there and the
        /// reason is thrown.
        private func materializeCloudModel(fileName: String, to mirrorURL: URL) throws {
            let area = resolveActiveArea()
            let modelsURL = try area.folder(DataAreaLayout.models)
            let realURL = modelsURL.appendingPathComponent(fileName, isDirectory: false)
            try ensureSingleFileDownloaded(realURL, area: area)

            let data: Data
            do { data = try readCloudModel(at: realURL).data } catch {
                try? FileManager.default.removeItem(at: mirrorURL)
                throw error
            }
            try FileManager.default.createDirectory(at: mirrorURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: mirrorURL, options: .atomic)
        }

        private func writeBackCloudModelChange(fileName: String, mirrorURL: URL) throws {
            let area = resolveActiveArea()
            let modelsURL = try area.folder(DataAreaLayout.models)
            guard let expectedObjectId = SmallFileKind.model.parseFileName(fileName) else {
                throw SharedFilesError.noSuchItem(MappedItemID.cloudModel(fileName).rawIdentifier)
            }
            let editedData = try Data(contentsOf: mirrorURL)
            guard !MappedModelSecretGuard.hasPlaintextSecrets(in: editedData) else {
                throw MappedFileProviderError.plaintextSecretsRejected
            }
            let editedPayload = try CloudModelPayloadCodec.decode(editedData)

            let realURL = modelsURL.appendingPathComponent(fileName, isDirectory: false)
            let existingMs = DataAreaItems.status(of: realURL) == .missing ? 0 : try readChangeableCloudModel(at: realURL).effectiveModifiedMs
            let nowMs = ConversationTimestamp.milliseconds(of: config.now())
            let updatedPayload = CloudModelPayloadCodec.updating(
                editedPayload,
                objectId: expectedObjectId,
                name: nil,
                minimumModifiedMs: max(existingMs + 1, nowMs),
            )
            let updatedData = try CloudModelPayloadCodec.encode(updatedPayload)
            guard !MappedModelSecretGuard.hasPlaintextSecrets(in: updatedData) else {
                throw MappedFileProviderError.plaintextSecretsRejected
            }
            try DataAreaFiles.writeSmallFile(updatedData, to: realURL)
            try? updatedData.write(to: mirrorURL, options: .atomic)
        }

        private func renameCloudModel(fileName: String, toName rawName: String) throws -> MappedFileProviderEntry {
            let area = resolveActiveArea()
            let modelsURL = try area.folder(DataAreaLayout.models)
            let newName = Self.stripExtension(rawName, ext: SmallFileKind.model.fileExtension)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !newName.isEmpty, !newName.contains("/"), !newName.contains("\0") else {
                throw SharedFilesError.invalidName(rawName)
            }

            let realURL = modelsURL.appendingPathComponent(fileName, isDirectory: false)
            try ensureSingleFileDownloaded(realURL, area: area)

            let existingPayload = try readChangeableCloudModel(at: realURL)
            let nowMs = ConversationTimestamp.milliseconds(of: config.now())
            let updatedPayload = CloudModelPayloadCodec.updating(
                existingPayload,
                objectId: nil,
                name: newName,
                minimumModifiedMs: max(existingPayload.effectiveModifiedMs + 1, nowMs),
            )
            let updatedData = try CloudModelPayloadCodec.encode(updatedPayload)
            try DataAreaFiles.writeSmallFile(updatedData, to: realURL)

            removeMirrorSlot(category: "cmodel", key: fileName)
            return try entry(for: .cloudModel(fileName))
        }

        private func deleteCloudModel(fileName: String) throws {
            let area = resolveActiveArea()
            let modelsURL = try area.folder(DataAreaLayout.models)
            let deletedURL = try area.folder(DataAreaLayout.deleted)
            guard let objectId = SmallFileKind.model.parseFileName(fileName) else {
                throw SharedFilesError.noSuchItem(MappedItemID.cloudModel(fileName).rawIdentifier)
            }
            let realURL = modelsURL.appendingPathComponent(fileName, isDirectory: false)
            guard DataAreaItems.status(of: realURL) != .missing else {
                throw SharedFilesError.noSuchItem(MappedItemID.cloudModel(fileName).rawIdentifier)
            }

            // 1. Write Deleted/<objectId>.fdmodel marker FIRST (coordinated).
            let markerURL = deletedURL.appendingPathComponent(SmallFileKind.model.fileName(for: objectId), isDirectory: false)
            try DataAreaFiles.writeSmallFile(Data(), to: markerURL)

            // 2. Remove real .fdmodel file via NSFileCoordinator (only if downloaded).
            if DataAreaItems.status(of: realURL) == .downloaded {
                try DataAreaFiles.remove(realURL)
            }

            // 3. Remove mirror cache.
            removeMirrorSlot(category: "cmodel", key: fileName)
        }

        private func importCloudModel(from sourceURL: URL) throws -> MappedFileProviderEntry {
            let area = resolveActiveArea()
            let modelsURL = try area.folder(DataAreaLayout.models)
            let deletedURL = try area.folder(DataAreaLayout.deleted)

            let data = try DataAreaFiles.read(sourceURL)
            // CRITICAL SECRET GUARD: reject any imported .fdmodel containing plaintext secrets or corrupt payload.
            guard !MappedModelSecretGuard.hasPlaintextSecrets(in: data) else {
                throw MappedFileProviderError.plaintextSecretsRejected
            }
            let payload = try CloudModelPayloadCodec.decode(data)
            var targetObjectId = payload.objectId
            guard SmallFileKind.isValidObjectId(targetObjectId) else {
                throw MappedFileProviderError.invalidDocument("Cloud model objectId is invalid")
            }

            // Small-file tombstones always win: if Deleted/<id>.fdmodel exists, assign a fresh objectId so it isn't immediately purged.
            let existingDeletedMarker = deletedURL.appendingPathComponent(SmallFileKind.model.fileName(for: targetObjectId), isDirectory: false)
            let isDeleted = DataAreaItems.status(of: existingDeletedMarker) != .missing
                || DataAreaItems.list(in: deletedURL).contains {
                    guard let parsed = SmallFileKind.parseMarkerName($0.name) else { return false }
                    return parsed.kind == .model && parsed.id.lowercased() == targetObjectId.lowercased()
                }
            let finalData: Data
            if isDeleted {
                targetObjectId = UUID().uuidString
                let rekeyed = CloudModelPayloadCodec.updating(
                    payload,
                    objectId: targetObjectId,
                    name: nil,
                    minimumModifiedMs: ConversationTimestamp.milliseconds(of: config.now()),
                )
                finalData = try CloudModelPayloadCodec.encode(rekeyed)
            } else {
                finalData = try CloudModelPayloadCodec.encode(payload)
            }

            let fileName = SmallFileKind.model.fileName(for: targetObjectId)
            let targetURL = modelsURL.appendingPathComponent(fileName, isDirectory: false)
            // Never over a model file that still holds its key, or is damaged and may hold it, which would be lost: the copies
            // Files has come without it.
            if let existing = try DataAreaFiles.readIfPresent(targetURL) {
                switch Self.contents(ofModelData: existing) {
                case .usable(_, _, isCleaned: false): break
                case .usable: throw MappedFileProviderError.unavailable(.modelKeepsKey)
                case let .unusable(reason, _, _): throw MappedFileProviderError.unavailable(reason)
                }
            }
            try DataAreaFiles.writeSmallFile(finalData, to: targetURL)

            return try entry(for: .cloudModel(fileName))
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
                let reason = Self.reason(for: error, at: dirURL)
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
            let isPackage = values?.isPackage ?? false
            let isDirectory = (values?.isDirectory ?? false) && !isPackage
            let type: UTType = isDirectory ? .folder : (values?.contentType ?? UTType(filenameExtension: url.pathExtension) ?? .data)
            let childCount: Int? = if isDirectory {
                (try? FileManager.default.contentsOfDirectory(atPath: url.path))?.filter { !$0.hasPrefix(".") }.count
            } else {
                nil
            }
            let size = Int64(values?.totalFileSize ?? values?.fileSize ?? 0)
            let id = MappedItemID.localModel(rel)
            let capabilities: NSFileProviderItemCapabilities = isDirectory
                ? [.allowsContentEnumerating, .allowsAddingSubItems, .allowsRenaming, .allowsReparenting, .allowsDeleting]
                : [.allowsReading, .allowsWriting, .allowsRenaming, .allowsReparenting, .allowsDeleting]
            return MappedFileProviderEntry(
                identifier: id.rawIdentifier,
                parentIdentifier: id.parent.rawIdentifier,
                name: url.lastPathComponent,
                isDirectory: isDirectory,
                typeIdentifier: type.identifier,
                size: isDirectory ? 0 : size,
                creationDate: values?.creationDate,
                modificationDate: values?.contentModificationDate,
                childCount: childCount,
                isDownloaded: nil,
                isDownloading: nil,
                capabilities: capabilities,
            )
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
            try DataAreaFiles.writing(realURL, options: .forReplacing) { coordinatedTarget in
                let fm = FileManager.default
                try fm.createDirectory(at: coordinatedTarget.deletingLastPathComponent(), withIntermediateDirectories: true)
                let staging = coordinatedTarget.deletingLastPathComponent().appendingPathComponent(".stage-\(UUID().uuidString)")
                defer { try? fm.removeItem(at: staging) }
                try fm.copyItem(at: mirrorURL, to: staging)
                try Self.replaceDirectoryOrFileAtomically(at: coordinatedTarget, with: staging)
            }
        }

        private func createLocalModelDirectory(named name: String, in parentRel: String?) throws -> MappedFileProviderEntry {
            guard SharedFilesFolder.isValidName(name), !name.hasPrefix(".") else {
                throw SharedFilesError.invalidName(name)
            }
            let parentURL = parentRel.map { config.localModelsURL.appendingPathComponent($0, isDirectory: true) } ?? config.localModelsURL
            try ensureNoLocalModelCollision(named: name, in: parentURL, parentRel: parentRel, excluding: nil)
            let destURL = parentURL.appendingPathComponent(name, isDirectory: true)
            try DataAreaFiles.writing(destURL) { coordinatedDest in
                try FileManager.default.createDirectory(at: coordinatedDest.deletingLastPathComponent(), withIntermediateDirectories: true)
                try FileManager.default.createDirectory(at: coordinatedDest, withIntermediateDirectories: false)
            }
            let childRel = parentRel.map { "\($0)/\(name)" } ?? name
            return makeLocalModelEntry(at: destURL, relativePath: childRel)
        }

        private func importLocalModel(from sourceURL: URL, into parentRel: String?) throws -> MappedFileProviderEntry {
            let name = sourceURL.lastPathComponent
            guard SharedFilesFolder.isValidName(name), !name.hasPrefix(".") else {
                throw SharedFilesError.invalidName(name)
            }
            let parentURL = parentRel.map { config.localModelsURL.appendingPathComponent($0, isDirectory: true) } ?? config.localModelsURL
            try ensureNoLocalModelCollision(named: name, in: parentURL, parentRel: parentRel, excluding: nil)
            let destURL = parentURL.appendingPathComponent(name)
            try DataAreaFiles.reading(sourceURL, writing: destURL) { coordinatedSource, coordinatedDest in
                try FileManager.default.createDirectory(at: coordinatedDest.deletingLastPathComponent(), withIntermediateDirectories: true)
                try FileManager.default.copyItem(at: coordinatedSource, to: coordinatedDest)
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
            let targetName = newName ?? sourceURL.lastPathComponent
            guard SharedFilesFolder.isValidName(targetName), !targetName.hasPrefix(".") else {
                throw SharedFilesError.invalidName(targetName)
            }
            let destParentURL = targetParentRel.map { config.localModelsURL.appendingPathComponent($0, isDirectory: true) } ?? config.localModelsURL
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

        private func removeMirrorSlot(category: String, key: String) {
            let hash = Self.sha256Hex(key)
            let slot = config.mirrorRootURL
                .appendingPathComponent(category, isDirectory: true)
                .appendingPathComponent(hash, isDirectory: true)
            try? FileManager.default.removeItem(at: slot)
            cache.withLock { _ = $0.mirrorIdBySlotKey.removeValue(forKey: "\(category)/\(hash)") }
        }

        private func postDarwinDidChangeNotification() {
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

        private static func replaceFileAtomically(at url: URL, with data: Data) throws {
            let fm = FileManager.default
            let folder = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: url, create: true)
            defer { try? fm.removeItem(at: folder) }
            let temporary = folder.appendingPathComponent(url.lastPathComponent, isDirectory: false)
            try data.write(to: temporary)
            let handle = try FileHandle(forUpdating: temporary)
            try handle.synchronize()
            try handle.close()
            guard rename(temporary.path, url.path) == 0 else {
                throw CocoaError(
                    .fileWriteUnknown,
                    userInfo: [
                        NSFilePathErrorKey: url.path,
                        NSUnderlyingErrorKey: POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO),
                    ],
                )
            }
        }
    }

#endif
