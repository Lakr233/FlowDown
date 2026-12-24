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
    /// Handed on from one listing to the next (`reset`), so that what changed between them is told.
    var log = UbiquitousListingLog()

    var hasStorageQuotaError: Bool { !quotaPaths.isEmpty }
    var pendingUploadCount: Int { awaitingUpload.count }
    var currentDownloadFailures: [String: String] { downloadFailures }

    init(conversationsURL: URL, deletedURL: URL) {
        self.conversationsURL = conversationsURL
        self.deletedURL = deletedURL
        areaPrefix = UbiquitousMetadataPackageScanner.normalizedPrefix(of: conversationsURL.deletingLastPathComponent())
        conversationsPrefix = UbiquitousMetadataPackageScanner.normalizedPrefix(of: conversationsURL)
        deletedPrefix = UbiquitousMetadataPackageScanner.normalizedPrefix(of: deletedURL)
    }

    /// Starts over from every item.
    mutating func reset(to all: [Item]) -> DataAreaDiscovery {
        let log = log
        self = UbiquitousPackageListing(conversationsURL: conversationsURL, deletedURL: deletedURL)
        self.log = log
        for item in all { store(item, at: Self.path(of: item.url)) }
        let discovery = UbiquitousMetadataPackageScanner.discovery(from: all, conversationsURL: conversationsURL, deletedURL: deletedURL)
        downloadFailures = discovery.downloadFailures ?? [:]
        downloadedMarkers = discovery.deletedIds
        awaitingUpload = UbiquitousMetadataPackageScanner.pendingUploadPackagePaths(from: all, conversationsURL: conversationsURL)
        writeLog(of: Set(items.keys), isWhole: true)
        return discovery
    }

    /// Applies one update. Nil when a changed item was not known under its path (it was renamed, and its old path is not
    /// told): then every item has to be looked at.
    mutating func apply(added: [Item], changed: [Item], removed: [URL]) -> DataAreaDelta? {
        var touched: Set<Subject> = []
        let addedPaths = Set(added.map { Self.path(of: $0.url) })
        var counterpartsToEvict: [(Subject, String)] = []
        for item in changed {
            let path = Self.path(of: item.url)
            guard let subject = subject(of: path) else { continue }
            if items[subject]?[path] != nil || addedPaths.contains(path) { continue }
            // Downloading or evicting an item switches between `<name>` and `.<name>.icloud` within the same subject,
            // and downloading a package may report `conversation.jsonl` inside an already-known package: neither is a
            // cross-package rename and must not force a full query rescan.
            let counterpart = Self.counterpartPath(of: path)
            if items[subject]?[counterpart] != nil {
                counterpartsToEvict.append((subject, counterpart))
                continue
            }
            if items[subject] != nil, Self.isJsonlFile(path) { continue }
            return nil
        }
        for (subject, counterpart) in counterpartsToEvict {
            quotaPaths.remove(counterpart)
            items[subject]?[counterpart] = nil
            touched.insert(subject)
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
        for item in added {
            if let subject = store(item, at: Self.path(of: item.url)) { touched.insert(subject) }
        }
        for item in changed {
            let path = Self.path(of: item.url)
            if let subject = subject(of: path),
               let previous = items[subject]?[path],
               previous == item,
               item.downloadingStatus == NSMetadataUbiquitousItemDownloadingStatusNotDownloaded
            {
                // Download-progress tick with no tracked metadata change: avoid redundant disk/index work.
                continue
            }
            if let subject = store(item, at: path) { touched.insert(subject) }
        }

        let affected = touched.flatMap { (items[$0] ?? [:]).sorted { $0.key < $1.key }.map(\.value) }
        let now = touched.isEmpty
            ? DataAreaDiscovery()
            : UbiquitousMetadataPackageScanner.discovery(from: affected, conversationsURL: conversationsURL, deletedURL: deletedURL)
        let uploading = touched.isEmpty
            ? Set<String>()
            : UbiquitousMetadataPackageScanner.pendingUploadPackagePaths(from: affected, conversationsURL: conversationsURL)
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
                    // Not in the listing is not gone: only a marker that left the disk too stops applying.
                    if DataAreaItems.status(of: deletedURL.appendingPathComponent(id, isDirectory: false)) == .missing {
                        downloadedMarkers.remove(id)
                        delta.removedDeletedIds.insert(id)
                    }
                }
            }
        }
        delta.hasStorageQuotaError = hasStorageQuotaError
        delta.downloadFailures = downloadFailures
        writeLog(of: touched, isWhole: false)
        return delta
    }

    private mutating func writeLog(of subjects: Set<Subject>, isWhole: Bool) {
        var listed: [String: UbiquitousListingLog.Package?] = [:]
        var hasMarkers = isWhole
        for subject in subjects {
            switch subject {
            case let .package(path): listed[path] = .some(items[subject].map(Self.logged))
            case .marker: hasMarkers = true
            }
        }
        if hasMarkers { log.take(markers: downloadedMarkers) }
        guard isWhole || !listed.isEmpty else { return }
        let all = items.keys
        log.take(
            listed, isWhole: isWhole,
            packageCount: { all.count { if case .package = $0 { true } else { false } } }, markerCount: downloadedMarkers.count,
        )
    }

    /// What is said of a package is said of its jsonl, or of the package itself where iCloud lists only that.
    private static func logged(_ items: [String: Item]) -> UbiquitousListingLog.Package {
        let main = items.first { $0.key.hasSuffix(ConversationFileFormat.jsonlFileName) || $0.key.contains(ConversationFileFormat.jsonlFileName + ".") }
            ?? items.min { $0.key.utf8.count < $1.key.utf8.count }
        var package = UbiquitousListingLog.Package()
        if items.values.contains(where: \.hasUnresolvedConflicts) {
            package.state = .conflict
        } else if main?.value.downloadingStatus == NSMetadataUbiquitousItemDownloadingStatusNotDownloaded {
            package.state = .notDownloaded
        } else if main?.value.downloadingStatus == NSMetadataUbiquitousItemDownloadingStatusDownloaded {
            package.state = .newer
        }
        package.upload = if items.values.contains(where: \.isAwaitingUpload) { .waiting } else { main?.value.isUploaded == true ? .uploaded : .unknown }
        package.uploadError = items.values.compactMap(\.uploadingError).min()
        return package
    }

    private static func counterpartPath(of path: String) -> String {
        let url = URL(fileURLWithPath: path)
        let name = url.lastPathComponent
        let other = DataAreaItems.placeholderTarget(name) ?? DataAreaItems.placeholderName(for: name)
        return url.deletingLastPathComponent().appendingPathComponent(other).path
    }

    private static func isJsonlFile(_ path: String) -> Bool {
        let name = URL(fileURLWithPath: path).lastPathComponent
        let target = DataAreaItems.placeholderTarget(name) ?? name
        return target == ConversationFileFormat.jsonlFileName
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
