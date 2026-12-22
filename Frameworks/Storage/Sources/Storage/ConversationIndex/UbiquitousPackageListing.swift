import Foundation

/// The items `NSMetadataQuery` told of, kept so an update costs only the items it names while what is said of the whole
/// data area (storage quota, waiting uploads, download errors) stays complete.
struct UbiquitousPackageListing {
    typealias Item = UbiquitousMetadataPackageScanner.MetadataItemSnapshot

    private enum Subject: Hashable {
        case package(String)
        case marker(String)
    }

    private let conversationsURL: URL
    private let deletedURL: URL
    private let areaPrefix: String
    private let conversationsPrefix: String
    private let deletedPrefix: String

    /// Per package or marker, its items by path.
    private var items: [Subject: [String: Item]] = [:]
    private var quotaPaths: Set<String> = []
    private var downloadFailures: [String: String] = [:]
    private var awaitingUpload: Set<String> = []
    private var downloadedMarkers: Set<String> = []

    var hasStorageQuotaError: Bool { !quotaPaths.isEmpty }
    var pendingUploadCount: Int { awaitingUpload.count }

    init(conversationsURL: URL, deletedURL: URL) {
        self.conversationsURL = conversationsURL
        self.deletedURL = deletedURL
        areaPrefix = UbiquitousMetadataPackageScanner.normalizedPrefix(of: conversationsURL.deletingLastPathComponent())
        conversationsPrefix = UbiquitousMetadataPackageScanner.normalizedPrefix(of: conversationsURL)
        deletedPrefix = UbiquitousMetadataPackageScanner.normalizedPrefix(of: deletedURL)
    }

    /// Starts over from every item.
    mutating func reset(to all: [Item]) -> DataAreaDiscovery {
        self = UbiquitousPackageListing(conversationsURL: conversationsURL, deletedURL: deletedURL)
        for item in all { store(item, at: Self.path(of: item.url)) }
        let discovery = UbiquitousMetadataPackageScanner.discovery(from: all, conversationsURL: conversationsURL, deletedURL: deletedURL)
        downloadFailures = discovery.downloadFailures ?? [:]
        downloadedMarkers = discovery.deletedIds
        awaitingUpload = UbiquitousMetadataPackageScanner.pendingUploadPackagePaths(from: all, conversationsURL: conversationsURL)
        return discovery
    }

    /// Applies one update. Nil when a changed item was not known under its path (it was renamed, and its old path is not
    /// told): then every item has to be looked at.
    mutating func apply(added: [Item], changed: [Item], removed: [URL]) -> DataAreaDelta? {
        var touched: Set<Subject> = []
        for item in changed {
            guard let subject = subject(of: Self.path(of: item.url)) else { continue }
            guard items[subject]?[Self.path(of: item.url)] != nil else { return nil }
        }
        // Removed first: an item that was replaced is in both.
        for url in removed {
            let path = Self.path(of: url)
            quotaPaths.remove(path)
            guard let subject = subject(of: path) else { continue }
            items[subject]?[path] = nil
            if items[subject]?.isEmpty == true { items[subject] = nil }
            touched.insert(subject)
        }
        for item in added + changed {
            if let subject = store(item, at: Self.path(of: item.url)) { touched.insert(subject) }
        }

        let affected = touched.flatMap { (items[$0] ?? [:]).sorted { $0.key < $1.key }.map(\.value) }
        let now = UbiquitousMetadataPackageScanner.discovery(from: affected, conversationsURL: conversationsURL, deletedURL: deletedURL)
        let uploading = UbiquitousMetadataPackageScanner.pendingUploadPackagePaths(from: affected, conversationsURL: conversationsURL)
        var delta = DataAreaDelta(packages: now.packages, undownloadedDeletedIds: now.undownloadedDeletedIds)
        let listed = Set(now.packages.map(\.relativePath))
        for subject in touched {
            switch subject {
            case let .package(path):
                if !listed.contains(path) { delta.removedPaths.insert(path) }
                downloadFailures[path] = now.downloadFailures?[path]
                if uploading.contains(path) { awaitingUpload.insert(path) } else { awaitingUpload.remove(path) }
            case let .marker(id):
                if now.deletedIds.contains(id) {
                    if downloadedMarkers.insert(id).inserted { delta.addedDeletedIds.insert(id) }
                } else if downloadedMarkers.contains(id), items[subject] == nil {
                    downloadedMarkers.remove(id)
                    // Not in the listing is not gone: only a marker that left the disk too stops applying.
                    if DataAreaItems.status(of: deletedURL.appendingPathComponent(id, isDirectory: false)) == .missing {
                        delta.removedDeletedIds.insert(id)
                    }
                }
            }
        }
        delta.hasStorageQuotaError = hasStorageQuotaError
        delta.downloadFailures = downloadFailures
        return delta
    }

    @discardableResult
    private mutating func store(_ item: Item, at path: String) -> Subject? {
        if item.isQuotaError, path.hasPrefix(areaPrefix) || path.hasPrefix(conversationsPrefix) || path.hasPrefix(deletedPrefix) {
            quotaPaths.insert(path)
        } else {
            quotaPaths.remove(path)
        }
        guard let subject = subject(of: path) else { return nil }
        items[subject, default: [:]][path] = item
        return subject
    }

    private static func path(of url: URL) -> String { url.standardizedFileURL.resolvingSymlinksInPath().path }

    private func subject(of path: String) -> Subject? {
        if path.hasPrefix(deletedPrefix) {
            let name = String(path.dropFirst(deletedPrefix.count))
            guard !name.isEmpty, !name.contains("/") else { return nil }
            let id = (DataAreaItems.placeholderTarget(name) ?? name).lowercased()
            return ConversationDeletion.isValidMarkerConversationId(id) ? .marker(id) : nil
        }
        guard path.hasPrefix(conversationsPrefix) else { return nil }
        // Every item inside a package counts (a waiting upload, an attachment), not only its jsonl.
        let parts = path.dropFirst(conversationsPrefix.count).split(separator: "/").prefix(3).joined(separator: "/")
        return UbiquitousMetadataPackageScanner.normalizePackage(relativePath: parts, conversationsURL: conversationsURL).map { .package($0.0) }
    }
}
