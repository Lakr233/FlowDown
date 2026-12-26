import CryptoKit
import Foundation
import os

/// Errors thrown by `SmallFileStore` (never containing secret values).
public enum SmallFileStoreError: Error, Equatable, Sendable, CustomStringConvertible {
    case invalidObjectId(String)
    /// A deletion marker already exists for this object id; tombstones always win for small files.
    case deleted(kind: SmallFileKind, id: String)
    /// The file there is of a newer FlowDown, which knows more than this one could write.
    case newerVersion(kind: SmallFileKind, id: String)

    public var description: String {
        switch self {
        case let .invalidObjectId(id): "invalid small-file object id: \(id)"
        case let .deleted(kind, id): "\(kind.fileExtension) \(id) has a deletion marker"
        case let .newerVersion(kind, id): "\(kind.fileExtension) \(id) is of a newer version"
        }
    }
}

/// Outcome of resolving `NSFileVersion` conflict versions for one small file (`SmallFileStore.resolveConflicts`).
public enum SmallFileConflictResolution<T: SmallFilePayload>: Equatable, Sendable {
    case noConflicts
    case resolved(T)
    /// Current file and every conflict version failed to decode; file and conflict versions were left untouched.
    case unreadable
}

/// Result of scanning and loading all small files of one kind in a data area (`SmallFileStore.loadAll`).
public struct SmallFileLoadResult<T: SmallFilePayload>: Equatable, Sendable {
    public var items: [T]
    /// Lowercased object ids present in `Deleted/<id>.<ext>` (downloaded or placeholder).
    public var deletedIds: Set<String>
    /// Filenames of corrupt files with no valid conflict version (left untouched on disk).
    public var unreadableFiles: [String]
    /// Filenames of not-downloaded files whose background download was requested.
    public var downloadingFiles: [String]

    public init(
        items: [T] = [],
        deletedIds: Set<String> = [],
        unreadableFiles: [String] = [],
        downloadingFiles: [String] = [],
    ) {
        self.items = items
        self.deletedIds = deletedIds
        self.unreadableFiles = unreadableFiles
        self.downloadingFiles = downloadingFiles
    }
}

/// Summary of merging small-file deletion markers between two data areas (`SmallFileStore.mergeSmallFileMarkers`).
public struct SmallFileMarkerMerge: Equatable, Sendable {
    /// Marker filenames written into the first area (`<id>.<ext>`).
    public var writtenFirst: [String] = []
    /// Marker filenames written into the second area (`<id>.<ext>`).
    public var writtenSecond: [String] = []
    /// Downloaded small files removed on either side because the merged marker union now marks them deleted.
    public var removedFiles: [URL] = []

    public init(writtenFirst: [String] = [], writtenSecond: [String] = [], removedFiles: [URL] = []) {
        self.writtenFirst = writtenFirst
        self.writtenSecond = writtenSecond
        self.removedFiles = removedFiles
    }
}

/// Outcome of a bounded one-shot background download request pass for small files and small-file deletion markers.
public struct SmallFileBackgroundDownloadResult: Equatable, Sendable {
    public var totalUndownloadedCount = 0
    public var downloadRequestsIssued = 0
    public var hasMoreUndownloaded = false
    public var cancelled = false

    public init(
        totalUndownloadedCount: Int = 0,
        downloadRequestsIssued: Int = 0,
        hasMoreUndownloaded: Bool = false,
        cancelled: Bool = false,
    ) {
        self.totalUndownloadedCount = totalUndownloadedCount
        self.downloadRequestsIssued = downloadRequestsIssued
        self.hasMoreUndownloaded = hasMoreUndownloaded
        self.cancelled = cancelled
    }
}

/// Coordinated small-file storage for FlowDown 6.0 (`Models/*.fdmodel`, `MCP/*.fdmcp`, `Templates/*.fdtemplate`,
/// `ManagedModels/*.fdmm`, and `Deleted/<id>.<ext>`; step 3, commit 5; mapping sections 2.4, 2.6, 2.7, 2.13, 4; Ato review 2.M.1-2).
///
/// - Every file read, atomic write, conflict merge, and delete runs through `NSFileCoordinator` (`DataAreaFiles`) on
///   a background serial `DataAreaQueue.smallFiles(kind)`.
/// - Conflicts converge deterministically inside one coordinated `.forMerging` write: higher `effectiveModifiedMs`
///   wins; ties break by lexicographically larger raw bytes (commutative across 2, 3, or N versions); conflict
///   versions are marked resolved and removed inside the coordinated write.
/// - Corrupt files with no valid conflict version are NEVER overwritten or deleted; their filenames are logged and
///   counted in `unreadableFiles`.
/// - Tombstones ALWAYS win for small files (no late-record resurrection).
/// - Not-downloaded `.icloud` placeholders are never deleted or treated as stray files; background downloads are
///   requested immediately for all not-downloaded small files.
public enum SmallFileStore {
    // MARK: Saving

    /// Atomically writes `payload` to `<Kind>/<objectId>.<ext>` in `area` on `DataAreaQueue.smallFiles(T.kind)`.
    /// Refuses writing if `Deleted/<objectId>.<ext>` exists (tombstones always win for small files) or if `area` is read-only.
    public static func save<T: SmallFilePayload>(_ payload: T, in area: any DataArea) throws {
        let id = payload.fileObjectId
        guard SmallFileKind.isValidObjectId(id) else {
            throw SmallFileStoreError.invalidObjectId(id)
        }
        try DataAreaQueue.smallFiles(T.kind).run("save \(T.kind.fileName(for: id))") {
            try saveOnQueue(payload, in: area)
        }
    }

    /// Writes multiple small files of the same kind sequentially on `DataAreaQueue.smallFiles(T.kind)` (e.g. template reorder).
    public static func saveBatch<T: SmallFilePayload>(_ payloads: [T], in area: any DataArea) throws {
        guard !payloads.isEmpty else { return }
        try DataAreaQueue.smallFiles(T.kind).run("save \(payloads.count) \(T.kind.fileExtension) files") {
            for payload in payloads {
                try saveOnQueue(payload, in: area)
            }
        }
    }

    private static func saveOnQueue<T: SmallFilePayload>(_ payload: T, in area: any DataArea) throws {
        let id = payload.fileObjectId
        guard SmallFileKind.isValidObjectId(id) else {
            throw SmallFileStoreError.invalidObjectId(id)
        }
        let targetURL = T.kind.fileURL(in: area, id: id)
        if case let .readOnly(version) = area.access {
            throw DataAreaError.readOnly(path: targetURL.path, formatVersion: version)
        }
        if hasDeletionMarker(id: id, kind: T.kind, in: area) {
            throw SmallFileStoreError.deleted(kind: T.kind, id: id)
        }
        // Another device can have written it since the last load.
        if T.kind == .managedModel, let there = try DataAreaFiles.readIfPresent(targetURL), T.isFromNewerVersion(there) {
            throw SmallFileStoreError.newerVersion(kind: T.kind, id: id)
        }
        var data = try payload.encode()
        var recordedModifiedMs = payload.effectiveModifiedMs
        if var modelFile = payload as? CloudModelFile {
            let currentHash = SmallFileContentHashTracker.sha256Hex(of: data)
            if let previous = SmallFileContentHashTracker.entry(kind: .model, id: id, in: area),
               previous.sha256 != currentHash,
               modelFile.effectiveModifiedMs <= previous.modifiedMs
            {
                let bumpedMs = max(ConversationTimestamp.after(previous.modifiedMs), ConversationTimestamp.milliseconds(of: Date()))
                modelFile.modifiedMs = bumpedMs
                modelFile.modified = Date(timeIntervalSince1970: Double(bumpedMs) / 1000.0)
                data = try modelFile.encode()
                recordedModifiedMs = bumpedMs
            }
        }
        try DataAreaFiles.writeSmallFile(data, to: targetURL)
        if T.kind == .model {
            SmallFileContentHashTracker.record(data: data, modifiedMs: recordedModifiedMs, kind: .model, id: id, in: area)
        }
    }

    // MARK: Deleting

    /// Deletes a small file in the required order (mapping 2.4, 2.6, 2.7, 2.13):
    /// 1. Write deletion marker `Deleted/<id>.<ext>` (coordinated).
    /// 2. Remove `<Kind>/<id>.<ext>` if downloaded (coordinated; never removes `.icloud` placeholders).
    /// 3. Delete Keychain secret (for `.model` / `.mcp`) and clear any local secret-failure entry.
    public static func delete(
        id: String,
        kind: SmallFileKind,
        in area: any DataArea,
        secretStore: SecretStore? = nil,
    ) throws {
        guard SmallFileKind.isValidObjectId(id) else {
            throw SmallFileStoreError.invalidObjectId(id)
        }
        try DataAreaQueue.smallFiles(kind).run("delete \(kind.fileName(for: id))") {
            let markerURL = kind.markerURL(in: area, id: id)
            if case let .readOnly(version) = area.access {
                throw DataAreaError.readOnly(path: markerURL.path, formatVersion: version)
            }
            try DataAreaFiles.writeSmallFile(Data(), to: markerURL)

            // Remove any downloaded file matching `id` (case-insensitively on case-sensitive filesystems),
            // collecting matched original-case ids so case-sensitive Keychain accounts are also cleaned up.
            var secretAccountIds: [String] = []
            var seenAccounts: Set<String> = []
            func recordAccount(_ account: String) {
                if seenAccounts.insert(account).inserted {
                    secretAccountIds.append(account)
                }
            }
            for item in DataAreaItems.list(in: kind.folderURL(in: area)) where !item.isDirectory {
                guard let parsedId = kind.parseFileName(item.name), parsedId.lowercased() == id.lowercased() else {
                    continue
                }
                recordAccount(parsedId)
                if item.status == .downloaded {
                    try DataAreaFiles.remove(item.url)
                }
            }
            recordAccount(id)
            if kind == .model {
                SmallFileContentHashTracker.remove(kind: .model, id: id, in: area)
            }

            if let secretStore {
                switch kind {
                case .model:
                    let isShared = SharedSecretRecord.isShared(kind: .model, id: id, in: area)
                    for account in secretAccountIds {
                        if isShared {
                            try? secretStore.deleteLocalFallbackModelSecret(for: account)
                        } else {
                            try? secretStore.deleteModelSecret(for: account)
                        }
                    }
                    try? LocalSecretFailures.clearFailure(kind: .model, id: id, in: LocalSecretFailures.fileURL(for: area))
                case .mcp:
                    let isShared = SharedSecretRecord.isShared(kind: .mcp, id: id, in: area)
                    for account in secretAccountIds {
                        if isShared {
                            try? secretStore.deleteLocalFallbackMCPHeader(for: account)
                        } else {
                            try? secretStore.deleteMCPHeader(for: account)
                        }
                    }
                    try? LocalSecretFailures.clearFailure(kind: .mcp, id: id, in: LocalSecretFailures.fileURL(for: area))
                case .template, .managedModel:
                    break
                }
            }
        }
    }

    // MARK: Loading & Conflict Resolution

    /// Loads every valid small file of `type` in `area` on `DataAreaQueue.smallFiles(T.kind)`.
    ///
    /// - Tombstones in `Deleted/` always win: marked files are skipped and removed if downloaded (placeholders untouched).
    /// - Not-downloaded unmarked files have their background download requested immediately.
    /// - Conflict versions are resolved deterministically inside one coordinated `.forMerging` write.
    /// - Corrupt files with no valid conflict version are left untouched and reported in `unreadableFiles`.
    public static func loadAll<T: SmallFilePayload>(
        _ type: T.Type,
        in area: any DataArea,
        secretStore: SecretStore? = nil,
    ) -> SmallFileLoadResult<T> {
        do {
            return try DataAreaQueue.smallFiles(T.kind).run("load \(T.kind.folderName)") {
                loadAllOnQueue(type, in: area, secretStore: secretStore)
            }
        } catch {
            Logger.database.errorFile("[SmallFiles] cannot load \(T.kind.folderName): \(error.logCode)")
            return SmallFileLoadResult()
        }
    }

    /// Loads a single small file by id if present, not marked deleted, and downloaded (resolving conflicts first).
    public static func loadOne<T: SmallFilePayload>(
        _ type: T.Type,
        id: String,
        in area: any DataArea,
        secretStore: SecretStore? = nil,
    ) -> T? {
        guard SmallFileKind.isValidObjectId(id) else { return nil }
        return try? DataAreaQueue.smallFiles(T.kind).run("load \(T.kind.fileName(for: id))") {
            guard !hasDeletionMarker(id: id, kind: T.kind, in: area) else { return nil }
            let url = T.kind.fileURL(in: area, id: id)
            switch area.status(of: url) {
            case .missing:
                return nil
            case .notDownloaded:
                try? area.startDownloading(url)
                return nil
            case .downloaded:
                if !area.conflictVersions(of: url).isEmpty {
                    if let resolved = try? resolveConflictsOnQueue(at: url, as: type, in: area, secretStore: secretStore) {
                        switch resolved {
                        case let .resolved(payload): return payload
                        case .unreadable: return nil
                        case .noConflicts: break
                        }
                    }
                }
                var ignoredUnreadable: [String] = []
                return readSingleUnconflicted(
                    type,
                    at: url,
                    name: url.lastPathComponent,
                    in: area,
                    secretStore: secretStore,
                    unreadable: &ignoredUnreadable,
                )
            }
        }
    }

    /// Resolves `NSFileVersion` conflict versions for the small file at `url` inside one coordinated `.forMerging` write.
    @discardableResult
    public static func resolveConflicts<T: SmallFilePayload>(
        at url: URL,
        as type: T.Type,
        in area: any DataArea,
        secretStore: SecretStore? = nil,
    ) throws -> SmallFileConflictResolution<T> {
        try DataAreaQueue.smallFiles(T.kind).run("resolve conflicts of \(SyncLog.file(url.lastPathComponent))") {
            try resolveConflictsOnQueue(at: url, as: type, in: area, secretStore: secretStore)
        }
    }

    private static func loadAllOnQueue<T: SmallFilePayload>(
        _ type: T.Type,
        in area: any DataArea,
        secretStore: SecretStore?,
    ) -> SmallFileLoadResult<T> {
        var result = SmallFileLoadResult<T>()

        // 1. Collect all deletion markers for this kind (downloaded and not-downloaded).
        for item in DataAreaItems.list(in: area.deletedURL) where !item.isDirectory {
            guard let parsed = SmallFileKind.parseMarkerName(item.name), parsed.kind == T.kind else { continue }
            result.deletedIds.insert(parsed.id.lowercased())
            if item.status == .notDownloaded {
                try? area.startDownloading(item.url)
            }
        }

        // 2. Scan the kind's folder.
        var byLowerId: [String: (payload: T, rawSizeKey: String)] = [:]
        for item in DataAreaItems.list(in: T.kind.folderURL(in: area)) where !item.isDirectory {
            guard let idFromName = T.kind.parseFileName(item.name) else { continue }
            let lowerNameId = idFromName.lowercased()

            // Tombstone ALWAYS wins for small files.
            if result.deletedIds.contains(lowerNameId) {
                if item.status == .downloaded, !area.access.isReadOnly {
                    do {
                        try DataAreaFiles.remove(item.url)
                        if T.kind == .model {
                            SmallFileContentHashTracker.remove(kind: .model, id: idFromName, in: area)
                        }
                        Logger.database.infoFile("[SmallFiles] removed late-synced deleted file \(SyncLog.file(item.name))")
                    } catch {
                        Logger.database.errorFile("[SmallFiles] cannot remove deleted file \(SyncLog.file(item.name)): \(error.logCode)")
                    }
                }
                continue
            }

            switch item.status {
            case .missing:
                continue
            case .notDownloaded:
                // Small files are tiny: request background download right away (table 4) without touching placeholder.
                try? area.startDownloading(item.url)
                result.downloadingFiles.append(item.name)
                continue
            case .downloaded:
                break
            }

            let decoded: T?
            if !area.conflictVersions(of: item.url).isEmpty {
                do {
                    switch try resolveConflictsOnQueue(at: item.url, as: type, in: area, secretStore: secretStore) {
                    case let .resolved(payload):
                        decoded = payload
                    case .unreadable:
                        result.unreadableFiles.append(item.name)
                        continue
                    case .noConflicts:
                        decoded = readSingleUnconflicted(
                            type,
                            at: item.url,
                            name: item.name,
                            in: area,
                            secretStore: secretStore,
                            unreadable: &result.unreadableFiles,
                        )
                    }
                } catch DataAreaError.readOnly {
                    // Read-only data area: pick the best valid candidate in memory without writing.
                    decoded = bestReadableCandidate(type, at: item.url, in: area)
                    if decoded == nil {
                        Logger.database.errorFile("[SmallFiles] unreadable file \(SyncLog.file(item.name)) in read-only data area; left untouched")
                        result.unreadableFiles.append(item.name)
                        continue
                    }
                } catch {
                    Logger.database.errorFile("[SmallFiles] conflict resolution failed for \(SyncLog.file(item.name)): \(error.logCode)")
                    decoded = readSingleUnconflicted(
                        type,
                        at: item.url,
                        name: item.name,
                        in: area,
                        secretStore: secretStore,
                        unreadable: &result.unreadableFiles,
                    )
                }
            } else {
                decoded = readSingleUnconflicted(
                    type,
                    at: item.url,
                    name: item.name,
                    in: area,
                    secretStore: secretStore,
                    unreadable: &result.unreadableFiles,
                )
            }

            guard let payload = decoded else { continue }
            let payloadLowerId = payload.fileObjectId.lowercased()
            if result.deletedIds.contains(payloadLowerId) {
                if !area.access.isReadOnly {
                    try? DataAreaFiles.remove(item.url)
                    if T.kind == .model {
                        SmallFileContentHashTracker.remove(kind: .model, id: payload.fileObjectId, in: area)
                    }
                }
                continue
            }
            if let existing = byLowerId[payloadLowerId] {
                if payload.effectiveModifiedMs > existing.payload.effectiveModifiedMs
                    || (payload.effectiveModifiedMs == existing.payload.effectiveModifiedMs && item.name > existing.rawSizeKey)
                {
                    byLowerId[payloadLowerId] = (payload, item.name)
                }
            } else {
                byLowerId[payloadLowerId] = (payload, item.name)
            }
        }

        result.items = byLowerId.values.map(\.payload)
        result.unreadableFiles.sort()
        result.downloadingFiles.sort()
        return result
    }

    private static func readSingleUnconflicted<T: SmallFilePayload>(
        _ type: T.Type,
        at url: URL,
        name: String,
        in area: any DataArea,
        secretStore: SecretStore?,
        unreadable: inout [String],
    ) -> T? {
        let data: Data
        do {
            guard let read = try DataAreaFiles.readIfPresent(url) else { return nil }
            data = read
        } catch {
            Logger.database.errorFile("[SmallFiles] cannot read \(SyncLog.file(name)): \(error.logCode)")
            unreadable.append(name)
            return nil
        }
        let decoded: T
        do {
            decoded = try type.decode(from: data)
        } catch {
            let problem = type.isFromNewerVersion(data) ? "newer version of" : "corrupt"
            Logger.database.errorFile("[SmallFiles] \(problem) \(SyncLog.file(name)), leaving untouched: \(error.logCode)")
            unreadable.append(name)
            return nil
        }

        guard var modelFile = decoded as? CloudModelFile else {
            return decoded
        }

        let currentHash = SmallFileContentHashTracker.sha256Hex(of: data)
        let previous = SmallFileContentHashTracker.entry(kind: .model, id: modelFile.objectId, in: area)
        let handEditedWithoutTimestampBump = previous != nil
            && previous!.sha256 != currentHash
            && modelFile.effectiveModifiedMs <= previous!.modifiedMs
        if handEditedWithoutTimestampBump, let previous {
            let bumpedMs = max(ConversationTimestamp.after(previous.modifiedMs), ConversationTimestamp.milliseconds(of: Date()))
            modelFile.modifiedMs = bumpedMs
            modelFile.modified = Date(timeIntervalSince1970: Double(bumpedMs) / 1000.0)
        }

        let hasSecrets = CloudModelSecretSanitizer.hasPlaintextSecrets(in: modelFile)
        if hasSecrets {
            if let secretStore, !area.access.isReadOnly {
                let existing = secretStore.readModelSecret(for: modelFile)
                let sanitized = CloudModelSecretSanitizer.sanitize(modelFile, existingSecret: existing, isInAppEdit: false)
                if !sanitized.hasUnsanitizableContent, sanitized.didExtractSecrets {
                    let failureFile = LocalSecretFailures.fileURL(for: area)
                    do {
                        try secretStore.writeModelSecret(sanitized.secret, for: modelFile.objectId)
                        try? LocalSecretFailures.clearFailure(kind: .model, id: modelFile.objectId, in: failureFile)
                        let cleanData = try sanitized.file.encode()
                        try DataAreaFiles.writeSmallFile(cleanData, to: url)
                        SmallFileContentHashTracker.record(
                            data: cleanData,
                            modifiedMs: sanitized.file.effectiveModifiedMs,
                            kind: .model,
                            id: sanitized.file.objectId,
                            in: area,
                        )
                        return sanitized.file as? T
                    } catch {
                        try? LocalSecretFailures.recordFailure(kind: .model, id: modelFile.objectId, in: failureFile)
                        Logger.database.errorFile("[SmallFiles] Keychain write failed while sanitizing \(SyncLog.file(name)); keeping original file intact: \(error.logCode)")
                    }
                }
            }
            SmallFileContentHashTracker.record(
                data: data,
                modifiedMs: modelFile.effectiveModifiedMs,
                kind: .model,
                id: modelFile.objectId,
                in: area,
            )
            return modelFile as? T
        }

        if handEditedWithoutTimestampBump, !area.access.isReadOnly {
            if let bumpedData = try? modelFile.encode(), (try? DataAreaFiles.writeSmallFile(bumpedData, to: url)) != nil {
                SmallFileContentHashTracker.record(
                    data: bumpedData,
                    modifiedMs: modelFile.effectiveModifiedMs,
                    kind: .model,
                    id: modelFile.objectId,
                    in: area,
                )
                return modelFile as? T
            }
        }

        SmallFileContentHashTracker.record(
            data: data,
            modifiedMs: modelFile.effectiveModifiedMs,
            kind: .model,
            id: modelFile.objectId,
            in: area,
        )
        return modelFile as? T
    }

    private static func resolveConflictsOnQueue<T: SmallFilePayload>(
        at url: URL,
        as type: T.Type,
        in area: any DataArea,
        secretStore: SecretStore?,
    ) throws -> SmallFileConflictResolution<T> {
        let waiting = area.conflictVersions(of: url)
        guard !waiting.isEmpty else { return .noConflicts }
        if let current = try DataAreaFiles.readIfPresent(url), type.isFromNewerVersion(current) {
            Logger.database.infoFile("[SmallFiles] \(SyncLog.file(url.lastPathComponent)) is of a newer version; its conflict versions wait for it")
            return .unreadable
        }
        /// Nil for a version that cannot be read: it stays until it can be.
        func read(_ version: DataAreaConflictVersion) -> (data: Data, payload: T)? {
            guard let data = try? Data(contentsOf: version.url), let payload = try? type.decode(from: data) else { return nil }
            return (data, payload)
        }
        // Nothing to merge: a write each time the file is loaded would only tell iCloud and the watcher.
        if waiting.allSatisfy({ read($0) == nil }), let current = try DataAreaFiles.readIfPresent(url), (try? type.decode(from: current)) != nil {
            return .noConflicts
        }

        return try DataAreaFiles.writing(url, options: .forMerging) { actual in
            let conflicts = area.conflictVersions(of: actual)
            guard !conflicts.isEmpty else { return .noConflicts }
            let currentData = DataAreaItems.status(of: actual) == .missing ? nil : try Data(contentsOf: actual)
            var candidates: [(data: Data, payload: T)] = []
            if let currentData, let currentPayload = try? type.decode(from: currentData) {
                candidates.append((currentData, currentPayload))
            }
            var merged: [DataAreaConflictVersion] = []
            for version in conflicts {
                guard let candidate = read(version) else { continue }
                candidates.append(candidate)
                merged.append(version)
            }
            guard let winner = pickWinner(from: candidates) else {
                // Corrupt file with NO valid version: NEVER overwrite or delete!
                Logger.database.errorFile("[SmallFiles] corrupt \(SyncLog.file(actual.lastPathComponent)) with no valid conflict version; left untouched")
                return .unreadable
            }

            var finalPayload = winner.payload
            var finalData = winner.data

            // Never propagate unsanitized plaintext `.fdmodel` bytes during conflict resolution.
            if let winnerModel = winner.payload as? CloudModelFile,
               CloudModelSecretSanitizer.hasPlaintextSecrets(in: winner.data)
               || CloudModelSecretSanitizer.hasPlaintextSecrets(in: winnerModel)
            {
                let existing = secretStore?.readModelSecret(for: winnerModel)
                let sanitized = CloudModelSecretSanitizer.sanitize(winnerModel, existingSecret: existing, isInAppEdit: false)
                if let secretStore, sanitized.didExtractSecrets || sanitized.secretChanged {
                    let failureFile = LocalSecretFailures.fileURL(for: area)
                    do {
                        try secretStore.writeModelSecret(sanitized.secret, for: winnerModel.objectId)
                        try? LocalSecretFailures.clearFailure(kind: .model, id: winnerModel.objectId, in: failureFile)
                    } catch {
                        try? LocalSecretFailures.recordFailure(kind: .model, id: winnerModel.objectId, in: failureFile)
                        Logger.database.errorFile("[SmallFiles] Keychain write failed during conflict resolution of \(SyncLog.file(actual.lastPathComponent)); refusing to overwrite or propagate plaintext: \(error.logCode)")
                        throw error
                    }
                }
                let encodedClean = try sanitized.file.encode()
                if let typed = sanitized.file as? T {
                    finalPayload = typed
                    finalData = encodedClean
                }
            }

            if finalData != currentData {
                try DataAreaFiles.replaceItem(at: actual, with: finalData)
            }
            try area.versions.removeConflictVersions(merged, of: actual)
            if T.kind == .model {
                SmallFileContentHashTracker.record(
                    data: finalData,
                    modifiedMs: finalPayload.effectiveModifiedMs,
                    kind: .model,
                    id: finalPayload.fileObjectId,
                    in: area,
                )
            }
            Logger.database.infoFile("[SmallFiles] resolved \(merged.count) of \(conflicts.count) conflict version(s) of \(SyncLog.file(actual.lastPathComponent))")
            return .resolved(finalPayload)
        }
    }

    private static func bestReadableCandidate<T: SmallFilePayload>(
        _ type: T.Type,
        at url: URL,
        in area: any DataArea,
    ) -> T? {
        var candidates: [(data: Data, payload: T)] = []
        if let currentData = try? DataAreaFiles.readIfPresent(url), let currentPayload = try? type.decode(from: currentData) {
            candidates.append((currentData, currentPayload))
        }
        for version in area.conflictVersions(of: url) {
            if let versionData = try? Data(contentsOf: version.url), let versionPayload = try? type.decode(from: versionData) {
                candidates.append((versionData, versionPayload))
            }
        }
        return pickWinner(from: candidates)?.payload
    }

    /// Strict total order over valid candidate versions:
    /// 1. Higher `effectiveModifiedMs` wins.
    /// 2. Tie -> lexicographically larger raw file bytes wins.
    /// Guaranteed deterministic and commutative across any permutation of 2, 3, or N versions.
    static func pickWinner<T: SmallFilePayload>(from candidates: [(data: Data, payload: T)]) -> (data: Data, payload: T)? {
        candidates.max { lhs, rhs in
            let lms = lhs.payload.effectiveModifiedMs
            let rms = rhs.payload.effectiveModifiedMs
            if lms != rms { return lms < rms }
            return lhs.data.lexicographicallyPrecedes(rhs.data)
        }
    }

    // MARK: Tombstone Helpers & Two-Area Marker Merge (Ato review 2.M.2)

    /// Returns true if `Deleted/<id>.<ext>` exists in `area` (downloaded or `.icloud` placeholder; case-insensitive).
    public static func hasDeletionMarker(id: String, kind: SmallFileKind, in area: any DataArea) -> Bool {
        let lower = id.lowercased()
        let direct = kind.markerURL(in: area, id: id)
        if area.status(of: direct) != .missing { return true }
        for item in DataAreaItems.list(in: area.deletedURL) where !item.isDirectory {
            if let parsed = SmallFileKind.parseMarkerName(item.name), parsed.kind == kind, parsed.id.lowercased() == lower {
                return true
            }
        }
        return false
    }

    /// Merges small-file deletion markers (`Deleted/<id>.fdmodel | .fdmcp | .fdtemplate | .fdmm`) both ways between two data
    /// areas (`Local` <-> `iCloud`, commit 6 switching; Ato review 2.M.2).
    ///
    /// Small-file tombstones ALWAYS win: the union of markers on both sides is written to each writable area, any
    /// downloaded small file on either side whose id is in the merged marker union is removed (never touching `.icloud`
    /// placeholders), and repeating the merge changes nothing.
    @discardableResult
    public static func mergeSmallFileMarkers(of first: any DataArea, and second: any DataArea) throws -> SmallFileMarkerMerge {
        try DataAreaQueue.offMain("merge small-file deletion markers") {
            struct MarkerKey: Hashable {
                let kind: SmallFileKind
                let lowerId: String
            }

            func collect(in area: any DataArea) -> [MarkerKey: String] {
                var found: [MarkerKey: String] = [:]
                for item in DataAreaItems.list(in: area.deletedURL) where !item.isDirectory {
                    guard let parsed = SmallFileKind.parseMarkerName(item.name) else { continue }
                    if item.status == .notDownloaded {
                        try? area.startDownloading(item.url)
                    }
                    let key = MarkerKey(kind: parsed.kind, lowerId: parsed.id.lowercased())
                    if found[key] == nil { found[key] = parsed.id }
                }
                return found
            }

            let one = collect(in: first)
            let two = collect(in: second)
            let allKeys = Set(one.keys).union(two.keys).sorted {
                if $0.kind.rawValue != $1.kind.rawValue { return $0.kind.rawValue < $1.kind.rawValue }
                return $0.lowerId < $1.lowerId
            }

            var result = SmallFileMarkerMerge()
            for key in allKeys {
                let canonicalId = one[key] ?? two[key] ?? key.lowerId
                let fileName = key.kind.fileName(for: canonicalId)
                if one[key] == nil, !first.access.isReadOnly {
                    try DataAreaFiles.writeSmallFile(Data(), to: key.kind.markerURL(in: first, id: canonicalId))
                    result.writtenFirst.append(fileName)
                }
                if two[key] == nil, !second.access.isReadOnly {
                    try DataAreaFiles.writeSmallFile(Data(), to: key.kind.markerURL(in: second, id: canonicalId))
                    result.writtenSecond.append(fileName)
                }
            }

            // Enforce tombstones on both writable areas: remove downloaded files that are now marked deleted.
            for area in [first, second] where !area.access.isReadOnly {
                for kind in SmallFileKind.allCases {
                    let deletedLowerIds = Set(allKeys.filter { $0.kind == kind }.map(\.lowerId))
                    guard !deletedLowerIds.isEmpty else { continue }
                    for item in DataAreaItems.list(in: kind.folderURL(in: area)) where !item.isDirectory {
                        guard item.status == .downloaded,
                              let parsedId = kind.parseFileName(item.name),
                              deletedLowerIds.contains(parsedId.lowercased())
                        else { continue }
                        try DataAreaFiles.remove(item.url)
                        result.removedFiles.append(item.url)
                    }
                }
            }
            return result
        }
    }

    /// Scans `Deleted/` (small-file markers) and the metadata of every small-file folder without materializing
    /// dataless files, issuing at most `limit` one-shot `startDownloading` requests while respecting `shouldCancel`.
    public static func requestBoundedDownloads(
        in area: any DataArea,
        limit: Int,
        shouldCancel: @Sendable () -> Bool = { false },
    ) -> SmallFileBackgroundDownloadResult {
        guard !shouldCancel() else {
            return SmallFileBackgroundDownloadResult(cancelled: true)
        }
        let maxRequests = max(0, limit)
        var candidates: [URL] = []
        var seenPaths: Set<String> = []

        func appendCandidate(_ url: URL) {
            let key = url.standardizedFileURL.path
            if seenPaths.insert(key).inserted {
                candidates.append(url)
            }
        }

        DataAreaItems.withoutMaterializing {
            for item in DataAreaItems.list(in: area.deletedURL) where !item.isDirectory {
                guard SmallFileKind.parseMarkerName(item.name) != nil, item.status == .notDownloaded else { continue }
                appendCandidate(item.url)
            }
            for kind in SmallFileKind.allCases {
                for item in DataAreaItems.list(in: kind.folderURL(in: area)) where !item.isDirectory {
                    guard kind.parseFileName(item.name) != nil, item.status == .notDownloaded else { continue }
                    appendCandidate(item.url)
                }
            }
        }

        var result = SmallFileBackgroundDownloadResult(totalUndownloadedCount: candidates.count)
        for url in candidates.prefix(maxRequests) {
            if shouldCancel() {
                result.cancelled = true
                break
            }
            do {
                try area.startDownloading(url)
                result.downloadRequestsIssued += 1
            } catch {
                Logger.database.errorFile("[SmallFiles] background download request failed for \(SyncLog.file(url.lastPathComponent)): \(error.logCode)")
            }
        }
        result.hasMoreUndownloaded = candidates.count > result.downloadRequestsIssued
        return result
    }
}

// MARK: - Local Content-Hash Tracking for Manual Small-File Edits

/// Tracks SHA-256 content hashes and `effectiveModifiedMs` per small file so manual external edits (e.g. in Files app)
/// whose `modifiedMs` did not advance are detected and cleanly bumped. Persisted ONLY inside a registered local-state
/// folder (`Local/small-file-hashes.json`, never inside any data area).
enum SmallFileContentHashTracker {
    struct Entry: Codable, Equatable, Sendable {
        var sha256: String
        var modifiedMs: Int64
    }

    static let fileName = "small-file-hashes.json"

    private struct State {
        var cache: [String: [String: Entry]] = [:]
        var loadedAreas: Set<String> = []
    }

    private static let state = OSAllocatedUnfairLock(initialState: State())

    static func sha256Hex(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func entry(kind: SmallFileKind, id: String, in area: any DataArea) -> Entry? {
        let areaPath = area.rootURL.standardizedFileURL.path
        let localFile = localFileURL(for: area)
        let key = entryKey(kind: kind, id: id)
        return state.withLock { s in
            loadIfNeeded(&s, areaPath: areaPath, file: localFile)
            return s.cache[areaPath]?[key]
        }
    }

    static func record(data: Data, modifiedMs: Int64, kind: SmallFileKind, id: String, in area: any DataArea) {
        let areaPath = area.rootURL.standardizedFileURL.path
        let localFile = localFileURL(for: area)
        let key = entryKey(kind: kind, id: id)
        let entry = Entry(sha256: sha256Hex(of: data), modifiedMs: modifiedMs)
        let snapshotToPersist: [String: Entry]? = state.withLock { s in
            loadIfNeeded(&s, areaPath: areaPath, file: localFile)
            if s.cache[areaPath]?[key] == entry {
                return nil
            }
            s.cache[areaPath, default: [:]][key] = entry
            return localFile != nil ? s.cache[areaPath] : nil
        }
        if let localFile, let snapshotToPersist {
            persist(snapshotToPersist, to: localFile)
        }
    }

    static func remove(kind: SmallFileKind, id: String, in area: any DataArea) {
        let areaPath = area.rootURL.standardizedFileURL.path
        let localFile = localFileURL(for: area)
        let key = entryKey(kind: kind, id: id)
        let snapshotToPersist: [String: Entry]? = state.withLock { s in
            loadIfNeeded(&s, areaPath: areaPath, file: localFile)
            guard s.cache[areaPath]?.removeValue(forKey: key) != nil else { return nil }
            return localFile != nil ? (s.cache[areaPath] ?? [:]) : nil
        }
        if let localFile, let snapshotToPersist {
            persist(snapshotToPersist, to: localFile)
        }
    }

    private static func entryKey(kind: SmallFileKind, id: String) -> String {
        "\(kind.rawValue):\(id.lowercased())"
    }

    private static func localFileURL(for area: any DataArea) -> URL? {
        guard let folder = DataAreaRegistry.localFolder(for: area) else { return nil }
        return folder.appendingPathComponent(fileName, isDirectory: false)
    }

    private static func loadIfNeeded(_ state: inout State, areaPath: String, file: URL?) {
        guard !state.loadedAreas.contains(areaPath) else { return }
        state.loadedAreas.insert(areaPath)
        guard let file, FileManager.default.fileExists(atPath: file.path) else { return }
        do {
            let data = try Data(contentsOf: file)
            state.cache[areaPath] = try JSONDecoder().decode([String: Entry].self, from: data)
        } catch {
            let aside = LocalStateFiles.asideURL(for: file)
            try? FileManager.default.moveItem(at: file, to: aside)
            Logger.database.errorFile("[SmallFiles] small-file hash cache corrupt (\(error.logCode)), moved aside as \(aside.lastPathComponent)")
        }
    }

    private static func persist(_ entries: [String: Entry], to file: URL) {
        let manager = FileManager.default
        if entries.isEmpty {
            if manager.fileExists(atPath: file.path) {
                try? manager.removeItem(at: file)
            }
            return
        }
        do {
            try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try LocalStateFiles.encoded(entries).write(to: file, options: .atomic)
        } catch {
            Logger.database.errorFile("[SmallFiles] cannot persist small-file hash cache: \(error.logCode)")
        }
    }
}
