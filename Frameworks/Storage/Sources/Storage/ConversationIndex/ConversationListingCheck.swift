import Foundation

/// Checks a listing of the data area's packages against the disk before the index follows it.
///
/// iCloud's listing (`NSMetadataQuery`) lags the disk by seconds, and a directory scan is already old when its pass runs:
/// a package missing from a listing says nothing about the conversation. Only the disk does (the package or its
/// `.icloud` placeholder), and a look at it that fails says nothing either. Runs on the reconciler's queue.
struct ConversationListingCheck {
    /// What the disk says of one package.
    enum Presence: Equatable {
        case present(DataAreaPackageSnapshot)
        case absent
        /// The disk could not say (no container, no permission, an I/O error, a package without its file yet).
        case unknown(String)
    }

    struct Result {
        /// The listing with what the disk corrected.
        var discovery: DataAreaDiscovery
        /// Rows left exactly as they are, by package path: created here and not written yet, or not checkable now.
        var keptPaths: Set<String> = []
        /// Rows the listing does not have but the disk does, by package path.
        var onDiskPaths: Set<String> = []
        /// Why packages could not be checked, by path.
        var unknown: [String: String] = [:]

        /// Every row that stays without the listing having it: looked at again soon (`ConversationIndexReconciler`).
        var unlistedPaths: Set<String> { keptPaths.union(onDiskPaths) }
    }

    let area: any DataArea

    /// Whether something is at `url`; throws when that cannot be told (`FileManager.fileExists` says "no" then).
    static func isPresent(_ url: URL) throws -> Bool {
        var info = stat()
        if lstat(url.path, &info) == 0 { return true }
        let code = errno
        if code == ENOENT || code == ENOTDIR { return false }
        throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }

    /// Looks at one package with fresh resource values. Nothing is read or downloaded.
    func presence(of path: String) -> Presence {
        guard !path.isEmpty else { return .absent }
        let package = area.conversationsURL.appendingPathComponent(path, isDirectory: true)
        func placeholder(of url: URL) -> URL {
            url.deletingLastPathComponent().appendingPathComponent(DataAreaItems.placeholderName(for: url.lastPathComponent), isDirectory: false)
        }
        func snapshot(isDownloaded: Bool) -> Presence {
            let stat = isDownloaded ? LocalDirectoryPackageScanner.jsonlStat(of: ConversationPackage.jsonlURL(package: package)) : (size: -1, mtimeMs: -1)
            return .present(DataAreaPackageSnapshot(
                relativePath: path, packageURL: package, isDownloaded: isDownloaded, jsonlSize: stat.size, jsonlMtimeMs: stat.mtimeMs,
            ))
        }
        do {
            // Signed out, or the container is not mounted: every package looks gone.
            guard try Self.isPresent(area.rootURL.deletingLastPathComponent()) else { return .unknown("the data area's container is not there") }
            guard try Self.isPresent(package) else {
                return try Self.isPresent(placeholder(of: package)) ? snapshot(isDownloaded: false) : .absent
            }
            guard try DataAreaItems.readStatus(of: package) == .downloaded else { return snapshot(isDownloaded: false) }
            let jsonl = ConversationPackage.jsonlURL(package: package)
            guard try Self.isPresent(jsonl) else {
                return try Self.isPresent(placeholder(of: jsonl)) ? snapshot(isDownloaded: false) : .unknown("the package has no conversation file")
            }
            return try snapshot(isDownloaded: DataAreaItems.readStatus(of: jsonl) == .downloaded)
        } catch {
            return .unknown("\(error)")
        }
    }

    /// Whether the deletion marker of a conversation is on disk and downloaded.
    func hasMarker(_ id: String) -> Bool {
        ConversationDeletion.isValidMarkerConversationId(id)
            && DataAreaItems.status(of: ConversationDeletion.markerURL(root: area.conversationsURL, conversationId: id)) == .downloaded
    }

    /// - Parameters:
    ///   - listed: what the scanner said.
    ///   - rows: the index as it is.
    ///   - knownDeletedIds: the deletion markers the index knows of.
    ///   - pendingDeletions: the deletions this device has not finished.
    ///   - createdHere: packages of conversations made here which no listing has had yet.
    ///   - listsDisk: adds every package on disk the listing lacks (the first listing after launch, a rebuild).
    ///   - dropsAbsent: whether a row neither listed nor on disk goes.
    func check(
        _ listed: DataAreaDiscovery,
        rows: [ConversationIndexEntry],
        knownDeletedIds: Set<String>,
        pendingDeletions: [FDConvStore.PendingDeletion],
        createdHere: Set<String>,
        listsDisk: Bool,
        dropsAbsent: Bool,
    ) -> Result {
        var result = Result(discovery: listed)
        let deleting = pendingDeletions.filter { $0.marked && !$0.isPlaceholder }
        let deletingIds = Set(deleting.map(\.conversationId))
        let deletingPaths = Set(deleting.map(\.package)).union(pendingDeletions.filter(\.isPlaceholder).map(\.package))
        let rowsByPath = Dictionary(rows.map { ($0.packagePath, $0) }, uniquingKeysWith: { first, _ in first })
        let listedPaths = Set(listed.packages.map(\.relativePath))
        var packages: [DataAreaPackageSnapshot] = []

        // What the listing has: it must not take a row back to an older state than the disk's.
        for package in listed.packages {
            let row = rowsByPath[package.relativePath]
            let isOlder = package.isDownloaded
                ? row.map { $0.isDownloaded && ($0.jsonlSize != package.jsonlSize || $0.jsonlMtimeMs != package.jsonlMtimeMs) } ?? false
                : listsDisk || row?.isDownloaded == true || createdHere.contains(package.relativePath)
            guard isOlder else {
                packages.append(package)
                continue
            }
            switch presence(of: package.relativePath) {
            case let .present(fresh):
                packages.append(fresh)
            case .absent:
                packages.append(package)
            case let .unknown(reason):
                if row?.isDownloaded == true {
                    result.keptPaths.insert(package.relativePath)
                    result.unknown[package.relativePath] = reason
                } else {
                    packages.append(package)
                }
            }
        }

        // What the listing lacks: only the disk (or a deletion) can take it off the list.
        for row in rows where !listedPaths.contains(row.packagePath) {
            let path = row.packagePath
            guard !deletingIds.contains(row.id), !deletingPaths.contains(path) else { continue }
            switch presence(of: path) {
            case let .present(fresh):
                packages.append(fresh)
                result.onDiskPaths.insert(path)
            case .absent:
                let isDeleted = listed.deletedIds.contains(row.id) || hasMarker(row.id)
                if !isDeleted, createdHere.contains(path) || !dropsAbsent { result.keptPaths.insert(path) }
            case let .unknown(reason):
                result.keptPaths.insert(path)
                result.unknown[path] = reason
            }
        }

        if listsDisk {
            let disk = LocalDirectoryPackageScanner.scanDirectories(conversationsURL: area.conversationsURL, deletedURL: area.deletedURL)
            result.discovery.deletedIds.formUnion(disk.deletedIds)
            result.discovery.undownloadedDeletedIds.subtract(disk.deletedIds)
            for package in disk.packages
                where !listedPaths.contains(package.relativePath) && rowsByPath[package.relativePath] == nil && !deletingPaths.contains(package.relativePath)
            {
                packages.append(package)
                result.onDiskPaths.insert(package.relativePath)
            }
        }

        // A marker the listing does not have yet is still a marker.
        let unlistedIds = rows.filter { result.onDiskPaths.contains($0.packagePath) }.map(\.id)
        for id in knownDeletedIds.union(unlistedIds) where !result.discovery.deletedIds.contains(id) {
            if deletingIds.contains(id) || hasMarker(id) {
                result.discovery.deletedIds.insert(id)
                result.discovery.undownloadedDeletedIds.remove(id)
            }
        }

        packages.sort(by: LocalDirectoryPackageScanner.isNewerPackage)
        result.discovery.packages = packages
        return result
    }
}
