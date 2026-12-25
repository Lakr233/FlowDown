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
        /// The package's folder is here without its `conversation.jsonl` (being written, or damaged).
        case incomplete
        /// The disk could not say (no container, no permission, an I/O error).
        case unknown(String)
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
                return try Self.isPresent(placeholder(of: jsonl)) ? snapshot(isDownloaded: false) : .incomplete
            }
            return try snapshot(isDownloaded: DataAreaItems.readStatus(of: jsonl) == .downloaded)
        } catch {
            return .unknown(error.logCode)
        }
    }

    /// Whether the package at `path` has other capitals in its name or its folders' by now: the disk of a Mac finds it under the
    /// old name too.
    func isRenamed(_ path: String) -> Bool {
        let package = area.conversationsURL.appendingPathComponent(path, isDirectory: true)
        let count = path.split(separator: "/").count
        return [package, FilesCopy.placeholderURL(for: package)].contains { url in
            guard let found = try? url.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath else { return false }
            let (now, old) = (URL(fileURLWithPath: found).pathComponents.suffix(count), url.pathComponents.suffix(count))
            return now != old && now.map { $0.lowercased() } == old.map { $0.lowercased() }
        }
    }

    /// Whether the deletion marker of a conversation is on disk and downloaded.
    func hasMarker(_ id: String) -> Bool {
        ConversationDeletion.isValidMarkerConversationId(id)
            && DataAreaItems.status(of: ConversationDeletion.markerURL(root: area.conversationsURL, conversationId: id)) == .downloaded
    }
}
