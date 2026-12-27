import Foundation

/// What step 2's internal builds left in `Application Support/Conversations/`, moved at the first launch of step 3 with
/// the 6.0 path on (no user outside has them):
///
/// - the local state, first, before any package is touched (`moveLocalState`): each package's `.reply-draft.json` to
///   `Local/ReplyDrafts/<conversation id>.json`, the list of deletions in progress (`.pending-deletions.json`) to
///   `Local/pending-deletions.json` and the lists moved aside as damaged (`.pending-deletions.json.corrupt-*`) beside
///   it, as `pending-deletions.json.corrupt-*`; their bytes unchanged;
/// - then the packages into the data area's `Conversations/`, under the same path (`movePackages`): moved when the data
///   area has none there, merged into the one it has otherwise (step 1's union merge, `ConversationPackage.write`: the
///   records of both by id, the attachment files of both), then removed. The list's entries name packages by that path,
///   so they still name them.
///
/// Nothing is lost on the way: a file that cannot be moved stays where it is (logged) for the next launch, a package
/// whose header names another conversation than the one there, or that still holds a draft, stays, and so does every
/// package while the data area is read only, or when the one there is not downloaded yet (its download is asked for).
/// The folder goes once nothing is left in it.
public enum StepTwoFiles {
    public static let legacyReplyDraftFileName = ".reply-draft.json"
    public static let legacyPendingDeletionsFileName = ".pending-deletions.json"

    public struct Report: Equatable, Sendable {
        public var drafts = 0
        public var lists = 0
        public var packagesMoved = 0
        public var packagesMerged = 0
        /// The packages left in the old folder (their path under it).
        public var packagesLeft: [String] = []

        public init() {}

        mutating func add(_ other: Report) {
            drafts += other.drafts
            lists += other.lists
            packagesMoved += other.packagesMoved
            packagesMerged += other.packagesMerged
            packagesLeft += other.packagesLeft
        }
    }

    /// Moves the reply drafts in step 2's packages and its list of deletions (with the damaged ones) to `Local/`.
    public static func moveLocalState(from legacyRoot: URL, to directories: LocalDirectories) -> Report {
        var report = Report()
        let manager = FileManager.default
        guard manager.fileExists(atPath: legacyRoot.path) else { return report }
        for package in FDConvStore.packages(root: legacyRoot) {
            let draft = package.appendingPathComponent(legacyReplyDraftFileName, isDirectory: false)
            guard manager.fileExists(atPath: draft.path) else { continue }
            // A header that cannot be read names no conversation: the draft is kept under the package's name.
            let id = FDConvStore.conversationId(ofPackage: package) ?? "package-\(package.deletingPathExtension().lastPathComponent)"
            let target = directories.replyDrafts.appendingPathComponent("\(id).json", isDirectory: false)
            do {
                try manager.createDirectory(at: directories.replyDrafts, withIntermediateDirectories: true)
                if manager.fileExists(atPath: target.path) {
                    // Written since by step 3 for the same conversation: newer than the one step 2 left.
                    try manager.removeItem(at: draft)
                    Logger.database.infoFile("[DataArea] dropped step 2's reply draft of \(id): a newer one is in Local")
                } else {
                    try manager.moveItem(at: draft, to: target)
                    report.drafts += 1
                }
            } catch {
                Logger.database.errorFile("[DataArea] cannot move the reply draft of \(id) out of its package: \(error.logCode)")
            }
        }
        let list = legacyRoot.appendingPathComponent(legacyPendingDeletionsFileName, isDirectory: false)
        if manager.fileExists(atPath: list.path) {
            do {
                try manager.createDirectory(at: directories.local, withIntermediateDirectories: true)
                if !manager.fileExists(atPath: directories.pendingDeletions.path) {
                    try manager.moveItem(at: list, to: directories.pendingDeletions)
                } else if let entries = try? JSONDecoder().decode([FDConvStore.PendingDeletion].self, from: Data(contentsOf: list)) {
                    try FDConvStore.addPendingDeletions(entries, in: directories.pendingDeletions)
                    try manager.removeItem(at: list)
                } else {
                    try manager.moveItem(at: list, to: LocalStateFiles.asideURL(for: directories.pendingDeletions))
                }
                report.lists += 1
            } catch {
                Logger.database.errorFile("[DataArea] cannot move step 2's list of deletions: \(error.logCode)")
            }
        }
        let asidePrefix = legacyPendingDeletionsFileName + ".corrupt-"
        for name in (try? manager.contentsOfDirectory(atPath: legacyRoot.path)) ?? [] where name.hasPrefix(asidePrefix) {
            let source = legacyRoot.appendingPathComponent(name, isDirectory: false)
            var target = directories.local.appendingPathComponent(String(name.dropFirst()), isDirectory: false)
            var suffix = 1
            while manager.fileExists(atPath: target.path) {
                target = directories.local.appendingPathComponent("\(name.dropFirst())-\(suffix)", isDirectory: false)
                suffix += 1
            }
            do {
                try manager.createDirectory(at: directories.local, withIntermediateDirectories: true)
                try manager.moveItem(at: source, to: target)
                report.lists += 1
            } catch {
                Logger.database.errorFile("[DataArea] cannot move \(name): \(error.logCode)")
            }
        }
        if report != Report() {
            Logger.database.infoFile("[DataArea] moved step 2's local state: \(report.drafts) reply drafts, \(report.lists) lists of deletions")
        }
        return report
    }

    /// Moves (or merges) step 2's packages into the data area's `Conversations/`; the old folder goes once empty.
    public static func movePackages(from legacyRoot: URL, into area: any DataArea) -> Report {
        var report = Report()
        let manager = FileManager.default
        guard manager.fileExists(atPath: legacyRoot.path) else { return report }
        let packages = FDConvStore.packages(root: legacyRoot)
        guard !area.access.isReadOnly else {
            report.packagesLeft = packages.compactMap { FDConvStore.relativePath(ofPackage: $0, root: legacyRoot) }
            if !packages.isEmpty { Logger.database.errorFile("[DataArea] the data area is read only: step 2's \(packages.count) packages stay where they are") }
            return report
        }
        for package in packages {
            guard let path = FDConvStore.relativePath(ofPackage: package, root: legacyRoot) else { continue }
            let target = area.conversationsURL.appendingPathComponent(path, isDirectory: true)
            if manager.fileExists(atPath: package.appendingPathComponent(legacyReplyDraftFileName).path) {
                Logger.database.errorFile("[DataArea] \(SyncLog.package(path)) still holds a reply draft, it stays where it is")
                report.packagesLeft.append(path)
                continue
            }
            do {
                switch area.status(of: target) {
                case .missing:
                    try DataAreaFiles.move(package, to: target)
                    report.packagesMoved += 1
                case .notDownloaded:
                    try? area.startDownloading(target)
                    Logger.database.infoFile("[DataArea] \(SyncLog.package(path)) is in iCloud, not downloaded yet: step 2's copy stays for the next launch")
                    report.packagesLeft.append(path)
                case .downloaded:
                    let old = try ConversationPackage.read(package: package)
                    try DataAreaFiles.writing(target) { actual in
                        try ConversationPackage.write(jsonl: old.jsonl, attachments: old.attachments, to: actual)
                        try ConversationPackage.mergeFiles(from: package, into: actual, preserveConflicts: true)
                    }
                    try manager.removeItem(at: package)
                    report.packagesMerged += 1
                }
            } catch {
                Logger.database.errorFile("[DataArea] cannot move \(SyncLog.package(path)) into the data area, it stays where it is: \(error.logCode)")
                report.packagesLeft.append(path)
            }
        }
        removeEmptyFolders(legacyRoot)
        if !packages.isEmpty {
            Logger.database.infoFile("[DataArea] step 2's packages: \(report.packagesMoved) moved, \(report.packagesMerged) merged, \(report.packagesLeft.count) left")
        }
        return report
    }

    /// Removes the month and day folders under `root` that are empty, then `root` when it is (`rmdir`: a folder with
    /// anything in it stays).
    static func removeEmptyFolders(_ root: URL) {
        let manager = FileManager.default
        for month in (try? manager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] {
            for day in (try? manager.contentsOfDirectory(at: month, includingPropertiesForKeys: nil)) ?? [] {
                _ = rmdir(day.path)
            }
            _ = rmdir(month.path)
        }
        _ = rmdir(root.path)
    }
}
