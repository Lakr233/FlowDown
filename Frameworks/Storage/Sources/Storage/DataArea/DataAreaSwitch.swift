import Foundation

/// Summary of merging or copying data between `LocalData/` and an iCloud data area (step 3, commit 6;
/// mapping section 8, Ato review 2.M.1-2).
public struct DataAreaMergeReport: Equatable, Sendable {
    public var destinationReadOnly = false
    public var conversationMarkersWritten = 0
    public var smallFileMarkersWritten = 0
    public var conversationsCopied = 0
    public var conversationsMerged = 0
    public var conversationsSkippedDeleted = 0
    public var conversationsResurrected = 0
    public var smallFilesCopied = 0
    public var smallFilesMerged = 0
    public var smallFilesSkippedDeleted = 0
    public var waitingForDownload: [String] = []
    public var failedItems: [String] = []
    /// Left on this device because they wait for another iCloud account.
    public var waitingForOtherAccount: [String] = []

    public init() {}
}

/// Two-area data merger for switching between `LocalData/` and iCloud (step 3, commit 6; mapping sections 2.13 and 8;
/// Ato review 2.M.1-2):
///
/// - **Local -> iCloud (`mergeLocalIntoICloud`):** merges conversation and small-file deletion markers symmetrically
///   both ways, merges conversations (with conflict resolution + union merge + post-delete reply resurrection per 2.13)
///   and small files (`effectiveModifiedMs` / raw-byte tie-break), removes transferred local items, and enforces merged
///   markers on iCloud without ever touching `.icloud` placeholders.
/// - **iCloud -> Local (`copyICloudToLocal`):** copies downloaded markers, conversations, and small files into
///   `LocalData/` while NEVER modifying or deleting a single byte in `icloud` (even resolving iCloud conflict versions
///   in memory read-only before writing to `LocalData/`).
/// - All file I/O runs off the main thread through `DataAreaQueue` + `DataAreaFiles`.
public enum DataAreaMerger {
    /// Mode A (turning sync ON): merges `local` into `icloud`, preserving deletion markers symmetrically both ways.
    /// Refuses all writes and leaves both sides untouched if `icloud` is read-only.
    /// `excluding`: items in `local` that wait for another iCloud account (`ICloudMoveRecord`), left alone. `copied`: copies of
    /// what was in `icloud`, not made there again. `mergesMarkers` is false when only the rest is moved. Once `isStillCurrent`
    /// says no, everything left stays and is reported as failed.
    @discardableResult
    public static func mergeLocalIntoICloud(
        local: any DataArea,
        icloud: any DataArea,
        secretStore: SecretStore? = nil,
        excluding excluded: Set<String> = [],
        copied: Set<String> = [],
        mergesMarkers: Bool = true,
        isStillCurrent: () -> Bool = { true },
    ) throws -> DataAreaMergeReport {
        try DataAreaQueue.offMain("merge local data area into iCloud") {
            var report = DataAreaMergeReport()
            if icloud.access.isReadOnly {
                report.destinationReadOnly = true
                return report
            }

            try ensureStandardFolders(in: icloud)

            // 1. Merge deletion markers symmetrically both ways (Ato 2.M.2).
            if mergesMarkers {
                let convMarkerMerge = try ConversationDeletion.mergeMarkers(of: local, and: icloud)
                report.conversationMarkersWritten += convMarkerMerge.written.count
                for id in convMarkerMerge.waiting {
                    report.waitingForDownload.append("Deleted/\(id)")
                }
                let smallMarkerMerge = try SmallFileStore.mergeSmallFileMarkers(of: local, and: icloud)
                report.smallFileMarkersWritten += smallMarkerMerge.writtenFirst.count + smallMarkerMerge.writtenSecond.count
            }

            // 2. Merge conversations from local -> iCloud.
            let icloudMarkers = ConversationDeletion.markers(in: icloud.deletedURL)
            let localMarkers = ConversationDeletion.markers(in: local.deletedURL)

            for item in FDConvStore.packageItems(root: local.conversationsURL) {
                guard let relPath = FDConvStore.relativePath(ofPackage: item.url, root: local.conversationsURL) else {
                    continue
                }
                guard !excluded.contains(relPath) else {
                    report.waitingForOtherAccount.append(relPath)
                    continue
                }
                guard isStillCurrent() else {
                    report.failedItems.append(relPath)
                    continue
                }
                guard item.status == .downloaded else {
                    try? local.startDownloading(item.url)
                    report.waitingForDownload.append(relPath)
                    continue
                }
                let targetURL = icloud.conversationsURL.appendingPathComponent(relPath, isDirectory: true)
                if copied.contains(relPath), FDConvStore.packageStatus(of: targetURL) == .missing {
                    // One that cannot be removed stays in the record.
                    if !local.access.isReadOnly { try? DataAreaFiles.remove(item.url) }
                    continue
                }
                let loaded: LoadedPackage
                do {
                    loaded = try readPackageReadOnly(at: item.url, in: local, includeConflicts: false)
                } catch {
                    // Without its jsonl: the app was closed while this one was copied from iCloud.
                    if !local.access.isReadOnly, isContained(item.url, in: targetURL) {
                        try? DataAreaFiles.remove(item.url)
                        continue
                    }
                    Logger.database.errorFile("[DataAreaSwitch] cannot read local conversation \(SyncLog.package(relPath)): \(error.logCode)")
                    report.failedItems.append(relPath)
                    continue
                }
                for missingAttachment in loaded.undownloadedAttachments {
                    report.waitingForDownload.append("\(relPath)/attachments/\(missingAttachment)")
                }
                for missingFile in loaded.undownloadedFiles {
                    report.waitingForDownload.append("\(relPath)/files/\(missingFile)")
                }

                let localContents = ConversationFileContents.parse(loaded.jsonl)
                if let realId = localContents.header?.id?.lowercased(),
                   ConversationDeletion.isValidMarkerConversationId(realId)
                {
                    let icloudMarker = icloudMarkers[realId]
                    let localMarker = localMarkers[realId]
                    if icloudMarker == .notDownloaded || localMarker == .notDownloaded {
                        report.waitingForDownload.append(relPath)
                        continue
                    }
                    let effectiveDeletedAt = maxDeletedAt(icloudMarker, localMarker)
                    if let deletedAt = effectiveDeletedAt {
                        if ConversationDeletion.hasRecords(after: deletedAt, in: localContents) {
                            // Offline reply written after deletion (table 2.13): remove marker on both sides and merge.
                            let icloudMarkerURL = ConversationDeletion.markerURL(root: icloud.conversationsURL, conversationId: realId)
                            let localMarkerURL = ConversationDeletion.markerURL(root: local.conversationsURL, conversationId: realId)
                            try? DataAreaFiles.remove(icloudMarkerURL)
                            if !local.access.isReadOnly {
                                try? DataAreaFiles.remove(localMarkerURL)
                            }
                            report.conversationsResurrected += 1
                        } else {
                            if !local.access.isReadOnly, loaded.undownloadedAttachments.isEmpty, loaded.undownloadedFiles.isEmpty {
                                try? DataAreaFiles.remove(item.url)
                            }
                            report.conversationsSkippedDeleted += 1
                            continue
                        }
                    }
                }

                do {
                    switch FDConvStore.packageStatus(of: targetURL) {
                    case .notDownloaded:
                        try? icloud.startDownloading(targetURL)
                        report.waitingForDownload.append(relPath)
                    case .missing:
                        let skippedFiles = try DataAreaFiles.writing(targetURL) { actual -> [String] in
                            try ConversationPackage.write(jsonl: loaded.jsonl, attachments: loaded.attachments, to: actual)
                            return try ConversationPackage.mergeFiles(from: item.url, into: actual, preserveConflicts: true, skipUndownloaded: true)
                        }
                        for skipped in skippedFiles {
                            report.waitingForDownload.append("\(relPath)/files/\(skipped)")
                        }
                        report.conversationsCopied += 1
                        if !local.access.isReadOnly, loaded.undownloadedAttachments.isEmpty, loaded.undownloadedFiles.isEmpty, skippedFiles.isEmpty {
                            try? DataAreaFiles.remove(item.url)
                        }
                    case .downloaded:
                        try ConversationConflicts.resolve(package: targetURL, versions: icloud.versions)
                        let skippedFiles = try DataAreaFiles.writing(targetURL, options: .forMerging) { actual -> [String] in
                            try ConversationPackage.write(jsonl: loaded.jsonl, attachments: loaded.attachments, to: actual)
                            return try ConversationPackage.mergeFiles(from: item.url, into: actual, preserveConflicts: true, skipUndownloaded: true)
                        }
                        for skipped in skippedFiles {
                            report.waitingForDownload.append("\(relPath)/files/\(skipped)")
                        }
                        report.conversationsMerged += 1
                        if !local.access.isReadOnly, loaded.undownloadedAttachments.isEmpty, loaded.undownloadedFiles.isEmpty, skippedFiles.isEmpty {
                            try? DataAreaFiles.remove(item.url)
                        }
                    }
                } catch {
                    // A file that cannot be read cannot be merged, but one that is there already needs no merge.
                    if !local.access.isReadOnly, isContained(item.url, in: targetURL) {
                        try? DataAreaFiles.remove(item.url)
                        continue
                    }
                    Logger.database.errorFile("[DataAreaSwitch] cannot merge conversation \(SyncLog.package(relPath)) into iCloud: \(error.logCode)")
                    report.failedItems.append(relPath)
                }
            }

            removeEmptyDateSubfolders(in: local.conversationsURL)

            // Enforce merged conversation deletion markers on iCloud (removing packages deleted on Local while sync was
            // off, while still honoring table 2.13 post-delete replies on iCloud and clearing stale local markers).
            let cameBack = mergesMarkers && isStillCurrent() ? ConversationDeletion.cleanUp(root: icloud.conversationsURL).cameBack : []
            for resurrectedId in cameBack {
                report.conversationsResurrected += 1
                if !local.access.isReadOnly {
                    let localMarkerURL = ConversationDeletion.markerURL(root: local.conversationsURL, conversationId: resurrectedId)
                    try? DataAreaFiles.remove(localMarkerURL)
                }
            }

            // 3. Merge small files (`Models/`, `MCP/`, `Templates/`, `ManagedModels/`) from local -> iCloud.
            mergeSmallFiles(
                CloudModelFile.self, from: local, into: icloud, secretStore: secretStore, excluding: excluded, copied: copied,
                isStillCurrent: isStillCurrent, report: &report,
            )
            mergeSmallFiles(
                MCPServerFile.self, from: local, into: icloud, secretStore: secretStore, excluding: excluded, copied: copied,
                isStillCurrent: isStillCurrent, report: &report,
            )
            mergeSmallFiles(
                ChatTemplateFile.self, from: local, into: icloud, secretStore: secretStore, excluding: excluded, copied: copied,
                isStillCurrent: isStillCurrent, report: &report,
            )
            mergeSmallFiles(
                ManagedModelFile.self, from: local, into: icloud, secretStore: secretStore, excluding: excluded, copied: copied,
                isStillCurrent: isStillCurrent, report: &report,
            )

            report.waitingForDownload = Array(Set(report.waitingForDownload)).sorted()
            report.failedItems = Array(Set(report.failedItems)).sorted()
            return report
        }
    }

    /// Mode B (turning sync OFF): copies downloaded markers, conversations, and small files from `icloud` to `local`.
    /// NEVER modifies or deletes ANY file, conflict version, or marker inside `icloud`.
    @discardableResult
    public static func copyICloudToLocal(
        icloud: any DataArea,
        local: any DataArea,
        secretStore: SecretStore? = nil,
    ) throws -> DataAreaMergeReport {
        try DataAreaQueue.offMain("copy iCloud data area to local") {
            var report = DataAreaMergeReport()
            if local.access.isReadOnly {
                report.destinationReadOnly = true
                return report
            }

            try ensureStandardFolders(in: local)

            // 1. Copy conversation deletion markers (`icloud` -> `local`), never moving local markers earlier.
            let icloudMarkers = ConversationDeletion.markers(in: icloud.deletedURL)
            for id in icloudMarkers.keys.sorted() {
                switch icloudMarkers[id] {
                case .notDownloaded?:
                    report.waitingForDownload.append("Deleted/\(id)")
                case let .deletedAt(ms)?:
                    let targetMarker = ConversationDeletion.markerURL(root: local.conversationsURL, conversationId: id)
                    if try ConversationDeletion.writeMarker(at: targetMarker, deletedAt: ms) {
                        report.conversationMarkersWritten += 1
                    }
                case nil:
                    break
                }
            }

            // 2. Copy small-file deletion markers (`icloud` -> `local`) and remove newly marked local small files.
            var smallDeletedByKind: [SmallFileKind: Set<String>] = [:]
            for item in DataAreaItems.list(in: icloud.deletedURL) where !item.isDirectory {
                guard let parsed = SmallFileKind.parseMarkerName(item.name) else { continue }
                if item.status == .notDownloaded {
                    try? icloud.startDownloading(item.url)
                    report.waitingForDownload.append("Deleted/\(item.name)")
                }
                smallDeletedByKind[parsed.kind, default: []].insert(parsed.id.lowercased())
                if !SmallFileStore.hasDeletionMarker(id: parsed.id, kind: parsed.kind, in: local) {
                    try DataAreaFiles.writeSmallFile(Data(), to: parsed.kind.markerURL(in: local, id: parsed.id))
                    report.smallFileMarkersWritten += 1
                }
            }
            for item in DataAreaItems.list(in: local.deletedURL) where !item.isDirectory {
                guard let parsed = SmallFileKind.parseMarkerName(item.name) else { continue }
                smallDeletedByKind[parsed.kind, default: []].insert(parsed.id.lowercased())
            }
            for kind in SmallFileKind.allCases {
                let deletedLower = smallDeletedByKind[kind] ?? []
                guard !deletedLower.isEmpty else { continue }
                for item in DataAreaItems.list(in: kind.folderURL(in: local)) where !item.isDirectory {
                    guard item.status == .downloaded,
                          let id = kind.parseFileName(item.name),
                          deletedLower.contains(id.lowercased())
                    else { continue }
                    try DataAreaFiles.remove(item.url)
                }
            }

            // 3. Copy/merge downloaded `.fdconv` packages (`icloud` -> `local`), never modifying `icloud`.
            let localMarkers = ConversationDeletion.markers(in: local.deletedURL)
            for item in FDConvStore.packageItems(root: icloud.conversationsURL) {
                guard let relPath = FDConvStore.relativePath(ofPackage: item.url, root: icloud.conversationsURL) else {
                    continue
                }
                guard item.status == .downloaded else {
                    try? icloud.startDownloading(item.url)
                    report.waitingForDownload.append(relPath)
                    continue
                }
                let loaded: LoadedPackage
                do {
                    loaded = try readPackageReadOnly(at: item.url, in: icloud, includeConflicts: true)
                } catch {
                    Logger.database.errorFile("[DataAreaSwitch] cannot read iCloud conversation \(SyncLog.package(relPath)): \(error.logCode)")
                    report.failedItems.append(relPath)
                    continue
                }
                for missingAttachment in loaded.undownloadedAttachments {
                    report.waitingForDownload.append("\(relPath)/attachments/\(missingAttachment)")
                }
                for missingFile in loaded.undownloadedFiles {
                    report.waitingForDownload.append("\(relPath)/files/\(missingFile)")
                }

                let contents = ConversationFileContents.parse(loaded.jsonl)
                if let realId = contents.header?.id?.lowercased(),
                   ConversationDeletion.isValidMarkerConversationId(realId)
                {
                    if icloudMarkers[realId] == .notDownloaded || localMarkers[realId] == .notDownloaded {
                        report.waitingForDownload.append(relPath)
                        continue
                    }
                    if case let .deletedAt(ms)? = localMarkers[realId] {
                        if ConversationDeletion.hasRecords(after: ms, in: contents) {
                            let localMarkerURL = ConversationDeletion.markerURL(root: local.conversationsURL, conversationId: realId)
                            try? DataAreaFiles.remove(localMarkerURL)
                            report.conversationsResurrected += 1
                        } else {
                            report.conversationsSkippedDeleted += 1
                            continue
                        }
                    }
                }

                let targetURL = local.conversationsURL.appendingPathComponent(relPath, isDirectory: true)
                do {
                    switch FDConvStore.packageStatus(of: targetURL) {
                    case .notDownloaded:
                        report.waitingForDownload.append(relPath)
                    case .missing:
                        let skippedFiles = try DataAreaFiles.writing(targetURL) { actual -> [String] in
                            // The file first: a package without it could not be moved back (`ICloudMoveStore.beginCopy`).
                            try ConversationPackage.write(jsonl: loaded.jsonl, attachments: [:], to: actual)
                            try ConversationPackage.writeAttachments(loaded.attachments, merging: [loaded.jsonl], to: actual)
                            var skipped = try ConversationPackage.mergeFiles(from: item.url, into: actual, preserveConflicts: true, skipUndownloaded: true)
                            for conflictURL in loaded.conflictPackageURLs {
                                skipped += try ConversationPackage.mergeFiles(from: conflictURL, into: actual, preserveConflicts: true, skipUndownloaded: true)
                            }
                            for fileConflict in loaded.conflictUserFiles {
                                try ConversationPackage.mergeSingleFile(
                                    from: fileConflict.versionURL,
                                    relativePath: fileConflict.relativePath,
                                    into: actual,
                                    preserveConflicts: true,
                                )
                            }
                            return skipped
                        }
                        for skipped in skippedFiles {
                            report.waitingForDownload.append("\(relPath)/files/\(skipped)")
                        }
                        report.conversationsCopied += 1
                    case .downloaded:
                        let skippedFiles = try DataAreaFiles.writing(targetURL, options: .forMerging) { actual -> [String] in
                            try ConversationPackage.write(jsonl: loaded.jsonl, attachments: loaded.attachments, to: actual)
                            var skipped = try ConversationPackage.mergeFiles(from: item.url, into: actual, preserveConflicts: true, skipUndownloaded: true)
                            for conflictURL in loaded.conflictPackageURLs {
                                skipped += try ConversationPackage.mergeFiles(from: conflictURL, into: actual, preserveConflicts: true, skipUndownloaded: true)
                            }
                            for fileConflict in loaded.conflictUserFiles {
                                try ConversationPackage.mergeSingleFile(
                                    from: fileConflict.versionURL,
                                    relativePath: fileConflict.relativePath,
                                    into: actual,
                                    preserveConflicts: true,
                                )
                            }
                            return skipped
                        }
                        for skipped in skippedFiles {
                            report.waitingForDownload.append("\(relPath)/files/\(skipped)")
                        }
                        report.conversationsMerged += 1
                    }
                } catch {
                    Logger.database.errorFile("[DataAreaSwitch] cannot copy conversation \(SyncLog.package(relPath)) to local: \(error.logCode)")
                    report.failedItems.append(relPath)
                }
            }

            // Remove any stale local copy of a conversation deleted on iCloud (honoring 2.13 newer local replies).
            let cleanUp = ConversationDeletion.cleanUp(root: local.conversationsURL)
            report.conversationsResurrected += cleanUp.cameBack.count

            // 4. Copy/merge downloaded small files (`icloud` -> `local`), never modifying `icloud`.
            copySmallFilesReadOnly(
                CloudModelFile.self,
                from: icloud,
                into: local,
                deletedLowerIds: smallDeletedByKind[.model] ?? [],
                secretStore: secretStore,
                report: &report,
            )
            copySmallFilesReadOnly(
                MCPServerFile.self,
                from: icloud,
                into: local,
                deletedLowerIds: smallDeletedByKind[.mcp] ?? [],
                secretStore: secretStore,
                report: &report,
            )
            copySmallFilesReadOnly(
                ChatTemplateFile.self,
                from: icloud,
                into: local,
                deletedLowerIds: smallDeletedByKind[.template] ?? [],
                secretStore: secretStore,
                report: &report,
            )
            copySmallFilesReadOnly(
                ManagedModelFile.self,
                from: icloud,
                into: local,
                deletedLowerIds: smallDeletedByKind[.managedModel] ?? [],
                secretStore: secretStore,
                report: &report,
            )

            report.waitingForDownload = Array(Set(report.waitingForDownload)).sorted()
            report.failedItems = Array(Set(report.failedItems)).sorted()
            return report
        }
    }

    // MARK: Internals

    private struct LoadedPackage {
        var jsonl: Data
        var attachments: [String: Data]
        var undownloadedAttachments: [String]
        var undownloadedFiles: [String]
        var conflictPackageURLs: [URL]
        var conflictUserFiles: [(relativePath: String, versionURL: URL)] = []
    }

    /// Whether every file in the folder `package` is in `other` too, with the same bytes (streaming, never loading large
    /// files into memory).
    private static func isContained(_ package: URL, in other: URL) -> Bool {
        guard let items = try? DataAreaItems.contents(of: package) else { return false }
        return items.allSatisfy { item in
            if item.name == ConversationFileFormat.filesDirectoryName, item.isDirectory {
                return ConversationPackage.filesAreContained(from: package, in: other)
            }
            let there = other.appendingPathComponent(item.name, isDirectory: item.isDirectory)
            if item.isDirectory { return isContained(item.url, in: there) }
            guard item.status == .downloaded, DataAreaItems.status(of: there) == .downloaded else { return false }
            return (try? ConversationAttachmentFile.filesHaveEqualContent(item.url, there)) == true
        }
    }

    private static func ensureStandardFolders(in area: any DataArea) throws {
        let folders = [area.conversationsURL, area.deletedURL] + SmallFileKind.allCases.map { $0.folderURL(in: area) }
        for folder in folders where area.status(of: folder) == .missing {
            try DataAreaFiles.writing(folder) {
                try FileManager.default.createDirectory(at: $0, withIntermediateDirectories: true)
            }
        }
    }

    private static func maxDeletedAt(
        _ first: ConversationDeletion.Marker?,
        _ second: ConversationDeletion.Marker?,
    ) -> Int64? {
        var result: Int64?
        if case let .deletedAt(ms)? = first { result = ms }
        if case let .deletedAt(ms)? = second { result = result.map { max($0, ms) } ?? ms }
        return result
    }

    /// Reads a `.fdconv` package cleanly in a coordinated read. When `includeConflicts` is true (iCloud -> Local),
    /// also folds in any `NSFileVersion` conflict versions in memory without mutating the source area.
    /// Never loads `files/` contents into memory: scans metadata only to record undownloaded entries and trigger downloads.
    private static func readPackageReadOnly(
        at packageURL: URL,
        in source: any DataArea,
        includeConflicts: Bool,
    ) throws -> LoadedPackage {
        let jsonlVersions = includeConflicts ? source.conflictVersions(of: ConversationPackage.jsonlURL(package: packageURL)) : []
        let packageVersions = includeConflicts ? source.conflictVersions(of: packageURL) : []

        return try DataAreaFiles.reading(packageURL) { actual in
            let currentJsonlURL = ConversationPackage.jsonlURL(package: actual)
            let currentJsonl = try Data(contentsOf: currentJsonlURL)
            var attachments: [String: Data] = [:]
            var undownloaded: [String] = []
            var undownloadedFiles: [String] = []

            let attachmentsDir = actual.appendingPathComponent(ConversationFileFormat.attachmentsDirectoryName, isDirectory: true)
            for attItem in DataAreaItems.list(in: attachmentsDir) where !attItem.isDirectory {
                switch attItem.status {
                case .downloaded:
                    attachments[attItem.name] = try Data(contentsOf: attItem.url)
                case .notDownloaded:
                    try? source.startDownloading(attItem.url)
                    undownloaded.append(attItem.name)
                case .missing:
                    break
                }
            }

            func scanUndownloadedFiles(in packageRoot: URL) {
                let filesDir = ConversationPackage.filesURL(package: packageRoot)
                let basePath = filesDir.standardizedFileURL.path + "/"
                let missingURLs = (try? ConversationPackage.undownloadedFiles(in: packageRoot)) ?? []
                for missingURL in missingURLs {
                    try? source.startDownloading(missingURL)
                    let fullPath = missingURL.standardizedFileURL.path
                    if fullPath.hasPrefix(basePath) {
                        undownloadedFiles.append(String(fullPath.dropFirst(basePath.count)))
                    } else {
                        undownloadedFiles.append(missingURL.lastPathComponent)
                    }
                }
            }

            scanUndownloadedFiles(in: actual)

            var conflictUserFiles: [(relativePath: String, versionURL: URL)] = []
            if includeConflicts {
                for entry in ConversationConflicts.userFileConflicts(in: actual, versions: source.versions) {
                    for version in entry.conflicts {
                        let status = DataAreaItems.withoutMaterializing { DataAreaItems.status(of: version.url) }
                        if status == .notDownloaded {
                            try? source.startDownloading(version.url)
                            undownloadedFiles.append(entry.relativePath)
                        } else if status == .downloaded {
                            conflictUserFiles.append((entry.relativePath, version.url))
                        }
                    }
                }
            }

            if !jsonlVersions.isEmpty || !packageVersions.isEmpty {
                var files: [Data] = [currentJsonl]
                for version in jsonlVersions {
                    if let data = try? Data(contentsOf: version.url) { files.append(data) }
                }
                for version in packageVersions {
                    let versionJsonl = ConversationPackage.jsonlURL(package: version.url)
                    if let data = try? Data(contentsOf: versionJsonl) { files.append(data) }
                    let versionAttDir = version.url.appendingPathComponent(
                        ConversationFileFormat.attachmentsDirectoryName,
                        isDirectory: true,
                    )
                    for attItem in DataAreaItems.list(in: versionAttDir) where !attItem.isDirectory && attItem.status == .downloaded {
                        if attachments[attItem.name] == nil, let data = try? Data(contentsOf: attItem.url) {
                            attachments[attItem.name] = data
                        }
                    }
                    scanUndownloadedFiles(in: version.url)
                }
                let merged = (try? ConversationMerge.merge(files).data) ?? currentJsonl
                return LoadedPackage(
                    jsonl: merged,
                    attachments: attachments,
                    undownloadedAttachments: undownloaded,
                    undownloadedFiles: undownloadedFiles,
                    conflictPackageURLs: packageVersions.map(\.url),
                    conflictUserFiles: conflictUserFiles,
                )
            }

            return LoadedPackage(
                jsonl: currentJsonl,
                attachments: attachments,
                undownloadedAttachments: undownloaded,
                undownloadedFiles: undownloadedFiles,
                conflictPackageURLs: [],
                conflictUserFiles: conflictUserFiles,
            )
        }
    }

    private static func existingSmallFileURL(
        for id: String,
        kind: SmallFileKind,
        in area: any DataArea,
    ) -> (url: URL, status: DataAreaItemStatus) {
        let lower = id.lowercased()
        for item in DataAreaItems.list(in: kind.folderURL(in: area)) where !item.isDirectory {
            if let parsed = kind.parseFileName(item.name), parsed.lowercased() == lower {
                return (item.url, item.status)
            }
        }
        let direct = kind.fileURL(in: area, id: id)
        return (direct, area.status(of: direct))
    }

    private static func collectSmallFileDeletedLowerIds(kind: SmallFileKind, in areas: [any DataArea]) -> Set<String> {
        var deleted: Set<String> = []
        for area in areas {
            for item in DataAreaItems.list(in: area.deletedURL) where !item.isDirectory {
                if let parsed = SmallFileKind.parseMarkerName(item.name), parsed.kind == kind {
                    deleted.insert(parsed.id.lowercased())
                }
            }
        }
        return deleted
    }

    /// Ensures `.fdmodel` bytes written during a data-area switch/copy NEVER contain plaintext secrets.
    /// Returns clean bytes to write, or `nil` if sanitization failed (unsanitizable content or Keychain write failure),
    /// in which case callers must keep the source intact and record a failure rather than copying plaintext.
    private static func sanitizedDataForSmallFileWrite<T: SmallFilePayload>(
        rawData: Data,
        decodedPayload: T?,
        destinationArea: any DataArea,
        secretStore: SecretStore?,
        label: String,
    ) -> Data? {
        guard T.kind == .model else { return rawData }
        guard CloudModelSecretSanitizer.hasPlaintextSecrets(in: rawData) else { return rawData }
        guard let modelFile = (decodedPayload as? CloudModelFile) ?? (try? CloudModelFile.decode(from: rawData)) else {
            Logger.database.errorFile("[DataAreaSwitch] refusing to copy unreadable .fdmodel \(SyncLog.file(label)) that failed secret inspection")
            return nil
        }
        let existingSecret = secretStore?.readModelSecret(for: modelFile)
        let sanitized = CloudModelSecretSanitizer.sanitize(modelFile, existingSecret: existingSecret, isInAppEdit: false)
        guard !sanitized.hasUnsanitizableContent else {
            Logger.database.errorFile("[DataAreaSwitch] refusing to copy .fdmodel \(SyncLog.file(label)) with unsanitizable credentials")
            return nil
        }
        if let secretStore, sanitized.didExtractSecrets || sanitized.secretChanged {
            let failureFile = LocalSecretFailures.fileURL(for: destinationArea)
            do {
                try secretStore.writeModelSecret(sanitized.secret, for: modelFile.objectId)
                try? LocalSecretFailures.clearFailure(kind: .model, id: modelFile.objectId, in: failureFile)
            } catch {
                try? LocalSecretFailures.recordFailure(kind: .model, id: modelFile.objectId, in: failureFile)
                Logger.database.errorFile("[DataAreaSwitch] Keychain write failed for \(SyncLog.file(label)); refusing to copy plaintext: \(error.logCode)")
                return nil
            }
        }
        guard let cleanData = try? sanitized.file.encode(),
              !CloudModelSecretSanitizer.hasPlaintextSecrets(in: cleanData)
        else {
            Logger.database.errorFile("[DataAreaSwitch] sanitized .fdmodel \(SyncLog.file(label)) still failed secret check; refusing to copy")
            return nil
        }
        return cleanData
    }

    private static func mergeSmallFiles<T: SmallFilePayload>(
        _ type: T.Type,
        from local: any DataArea,
        into icloud: any DataArea,
        secretStore: SecretStore?,
        excluding excluded: Set<String>,
        copied: Set<String>,
        isStillCurrent: () -> Bool,
        report: inout DataAreaMergeReport,
    ) {
        let kind = T.kind
        let deletedLowerIds = collectSmallFileDeletedLowerIds(kind: kind, in: [local, icloud])

        for item in DataAreaItems.list(in: kind.folderURL(in: local)) where !item.isDirectory {
            guard let id = kind.parseFileName(item.name) else { continue }
            let label = "\(kind.folderName)/\(item.name)"
            guard !excluded.contains(label) else {
                report.waitingForOtherAccount.append(label)
                continue
            }
            guard isStillCurrent() else {
                report.failedItems.append(label)
                continue
            }

            if deletedLowerIds.contains(id.lowercased()) {
                if item.status == .downloaded, !local.access.isReadOnly {
                    try? DataAreaFiles.remove(item.url)
                }
                report.smallFilesSkippedDeleted += 1
                continue
            }
            guard item.status == .downloaded else {
                try? local.startDownloading(item.url)
                report.waitingForDownload.append(label)
                continue
            }

            let localData: Data
            do {
                localData = try DataAreaFiles.read(item.url)
            } catch {
                Logger.database.errorFile("[DataAreaSwitch] cannot read local \(SyncLog.file(label)): \(error.logCode)")
                report.failedItems.append(label)
                continue
            }

            let target = existingSmallFileURL(for: id, kind: kind, in: icloud)
            do {
                switch target.status {
                case .notDownloaded:
                    try? icloud.startDownloading(target.url)
                    report.waitingForDownload.append(label)
                case .missing where copied.contains(label):
                    if !local.access.isReadOnly { try DataAreaFiles.remove(item.url) }
                case .missing:
                    let localPayload = try? type.decode(from: localData)
                    guard let safeData = sanitizedDataForSmallFileWrite(
                        rawData: localData,
                        decodedPayload: localPayload,
                        destinationArea: icloud,
                        secretStore: secretStore,
                        label: label,
                    ) else {
                        report.failedItems.append(label)
                        continue
                    }
                    try DataAreaFiles.writeSmallFile(safeData, to: target.url)
                    report.smallFilesCopied += 1
                    if !local.access.isReadOnly {
                        try DataAreaFiles.remove(item.url)
                    }
                case .downloaded:
                    if !icloud.conflictVersions(of: target.url).isEmpty {
                        _ = try? SmallFileStore.resolveConflicts(at: target.url, as: type, in: icloud, secretStore: secretStore)
                    }
                    let targetData = try DataAreaFiles.read(target.url)
                    if localData != targetData, type.isFromNewerVersion(targetData) {
                        // Both stay until this device can read them.
                        report.failedItems.append(label)
                        continue
                    }
                    let localPayload = try? type.decode(from: localData)
                    let targetPayload = try? type.decode(from: targetData)
                    var candidates: [(data: Data, payload: T)] = []
                    if let localPayload { candidates.append((localData, localPayload)) }
                    if let targetPayload { candidates.append((targetData, targetPayload)) }
                    guard let winner = SmallFileStore.pickWinner(from: candidates) else {
                        // Neither can be read. The same bytes are in iCloud already.
                        if localData == targetData, !local.access.isReadOnly {
                            try DataAreaFiles.remove(item.url)
                        } else {
                            report.failedItems.append(label)
                        }
                        continue
                    }
                    guard let safeData = sanitizedDataForSmallFileWrite(
                        rawData: winner.data,
                        decodedPayload: winner.payload,
                        destinationArea: icloud,
                        secretStore: secretStore,
                        label: label,
                    ) else {
                        report.failedItems.append(label)
                        continue
                    }
                    if safeData != targetData {
                        try DataAreaFiles.writeSmallFile(safeData, to: target.url)
                    }
                    report.smallFilesMerged += 1
                    if localPayload != nil || localData == targetData {
                        if !local.access.isReadOnly {
                            try DataAreaFiles.remove(item.url)
                        }
                    } else {
                        // Local file was corrupt while target was valid: keep local file untouched rather than deleting.
                        report.failedItems.append(label)
                    }
                }
            } catch {
                Logger.database.errorFile("[DataAreaSwitch] cannot merge \(SyncLog.file(label)) into iCloud: \(error.logCode)")
                report.failedItems.append(label)
            }
        }
    }

    private static func copySmallFilesReadOnly<T: SmallFilePayload>(
        _ type: T.Type,
        from icloud: any DataArea,
        into local: any DataArea,
        deletedLowerIds: Set<String>,
        secretStore: SecretStore?,
        report: inout DataAreaMergeReport,
    ) {
        let kind = T.kind
        for item in DataAreaItems.list(in: kind.folderURL(in: icloud)) where !item.isDirectory {
            guard let id = kind.parseFileName(item.name) else { continue }
            let label = "\(kind.folderName)/\(item.name)"

            if deletedLowerIds.contains(id.lowercased()) {
                report.smallFilesSkippedDeleted += 1
                continue
            }
            guard item.status == .downloaded else {
                try? icloud.startDownloading(item.url)
                report.waitingForDownload.append(label)
                continue
            }

            let sourceData: Data
            let sourcePayload: T?
            do {
                let raw = try DataAreaFiles.read(item.url)
                var candidates: [(data: Data, payload: T)] = []
                if let decoded = try? type.decode(from: raw) {
                    candidates.append((raw, decoded))
                }
                // One of a newer version goes as it is: its older conflict versions cannot stand for it.
                let versions = type.isFromNewerVersion(raw) ? [] : icloud.conflictVersions(of: item.url)
                for version in versions {
                    if let versionData = try? Data(contentsOf: version.url),
                       let decoded = try? type.decode(from: versionData)
                    {
                        candidates.append((versionData, decoded))
                    }
                }
                if let best = SmallFileStore.pickWinner(from: candidates) {
                    sourceData = best.data
                    sourcePayload = best.payload
                } else {
                    sourceData = raw
                    sourcePayload = nil
                }
            } catch {
                Logger.database.errorFile("[DataAreaSwitch] cannot read iCloud \(SyncLog.file(label)): \(error.logCode)")
                report.failedItems.append(label)
                continue
            }

            let target = existingSmallFileURL(for: id, kind: kind, in: local)
            do {
                switch target.status {
                case .notDownloaded:
                    report.waitingForDownload.append(label)
                case .missing:
                    guard let safeData = sanitizedDataForSmallFileWrite(
                        rawData: sourceData,
                        decodedPayload: sourcePayload,
                        destinationArea: local,
                        secretStore: secretStore,
                        label: label,
                    ) else {
                        report.failedItems.append(label)
                        continue
                    }
                    try DataAreaFiles.writeSmallFile(safeData, to: target.url)
                    report.smallFilesCopied += 1
                case .downloaded:
                    let localData = try DataAreaFiles.read(target.url)
                    if type.isFromNewerVersion(localData) {
                        if localData != sourceData { report.failedItems.append(label) }
                        continue
                    }
                    let localPayload = try? type.decode(from: localData)
                    var candidates: [(data: Data, payload: T)] = []
                    if let sourcePayload { candidates.append((sourceData, sourcePayload)) }
                    if let localPayload { candidates.append((localData, localPayload)) }
                    guard let winner = SmallFileStore.pickWinner(from: candidates) else {
                        report.failedItems.append(label)
                        continue
                    }
                    guard let safeData = sanitizedDataForSmallFileWrite(
                        rawData: winner.data,
                        decodedPayload: winner.payload,
                        destinationArea: local,
                        secretStore: secretStore,
                        label: label,
                    ) else {
                        report.failedItems.append(label)
                        continue
                    }
                    if safeData != localData {
                        try DataAreaFiles.writeSmallFile(safeData, to: target.url)
                    }
                    report.smallFilesMerged += 1
                }
            } catch {
                Logger.database.errorFile("[DataAreaSwitch] cannot copy \(SyncLog.file(label)) to local: \(error.logCode)")
                report.failedItems.append(label)
            }
        }
    }

    private static func removeEmptyDateSubfolders(in conversationsRoot: URL) {
        let manager = FileManager.default
        for month in (try? manager.contentsOfDirectory(at: conversationsRoot, includingPropertiesForKeys: nil)) ?? [] {
            for day in (try? manager.contentsOfDirectory(at: month, includingPropertiesForKeys: nil)) ?? [] {
                _ = rmdir(day.path)
            }
            _ = rmdir(month.path)
        }
    }
}
