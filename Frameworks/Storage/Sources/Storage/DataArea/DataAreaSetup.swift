import Foundation

/// The app's folders in `Application Support/FlowDown/` (mapping section 一), never synced:
///
///     Local/                  this device's state: state.json, pending-deletions.json (+ .corrupt-*), ReplyDrafts/
///     LocalData/              the data area when it is not in iCloud (`LocalDataArea`)
///     Index/                  the index, a cache (commit 4): the only folder kept out of the device's backups
///
/// `Local/` and `LocalData/` stay in the backups, as `Documents/Objects.db` does today (Ato, question 3).
public struct LocalDirectories: Equatable, Sendable {
    public let applicationSupport: URL
    public let sharedLocalData: URL?

    public init(applicationSupport: URL, sharedLocalData: URL? = nil) {
        self.applicationSupport = applicationSupport.standardizedFileURL
        self.sharedLocalData = sharedLocalData?.standardizedFileURL
    }

    /// `Application Support/` of the app.
    public static func standard(sharedLocalData: URL? = nil) throws -> LocalDirectories {
        try LocalDirectories(
            applicationSupport: FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true),
            sharedLocalData: sharedLocalData,
        )
    }

    public var base: URL { applicationSupport.appendingPathComponent("FlowDown", isDirectory: true) }
    public var local: URL { base.appendingPathComponent("Local", isDirectory: true) }
    public var legacyLocalData: URL { base.appendingPathComponent("LocalData", isDirectory: true) }
    public var localData: URL { sharedLocalData ?? legacyLocalData }
    public var index: URL { base.appendingPathComponent("Index", isDirectory: true) }
    /// `Application Support/FlowDown/Index/<identity>/`: per-root-id cache folder, excluded from backups.
    public func indexDirectory(forIdentity identity: String) -> URL {
        let safe = identity.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "..", with: "_")
        return index.appendingPathComponent(safe.isEmpty ? "local" : safe, isDirectory: true)
    }

    /// `Application Support/FlowDown/Index/<identity>/index.sqlite`: disposable cache for one data area.
    public func indexFileURL(forIdentity identity: String) -> URL {
        indexDirectory(forIdentity: identity).appendingPathComponent("index.sqlite", isDirectory: false)
    }
    public var state: URL { local.appendingPathComponent("state.json", isDirectory: false) }
    public var migration: URL { local.appendingPathComponent(MigrationStateStore.fileName, isDirectory: false) }
    public var pendingDeletions: URL { local.appendingPathComponent(FDConvStore.pendingDeletionsFileName, isDirectory: false) }
    public var replyDrafts: URL { local.appendingPathComponent(FDConvStore.replyDraftsFolderName, isDirectory: true) }
    public var secretFailures: URL { local.appendingPathComponent(LocalSecretFailures.fileName, isDirectory: false) }
    /// Where step 2's internal builds kept the conversation packages (`FDConvStore.defaultRoot()`), with their local
    /// state beside them; moved into the data area by `StepTwoFiles`.
    public var legacyConversationsRoot: URL { applicationSupport.appendingPathComponent("Conversations", isDirectory: true) }

    /// Makes `Local/` and `Index/`, and marks `Index/` alone as kept out of backups.
    public func prepare() throws {
        let manager = FileManager.default
        try manager.createDirectory(at: local, withIntermediateDirectories: true)
        try manager.createDirectory(at: index, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var index = index
        try index.setResourceValues(values)
    }
}

/// Compares archived `FileManager.ubiquityIdentityToken` values by unarchiving and calling `isEqual(_:)`
/// (Ato 5711 item 2), because `NSKeyedArchiver` byte representations are not guaranteed stable across OS upgrades.
public enum DataAreaAccountIdentity {
    /// Unarchives a token previously archived by `DataAreaEnvironment.archivedIdentityToken()`.
    /// Uses `NSKeyedUnarchiver(forReadingFrom:)` with `requiresSecureCoding = false` so both Apple's private
    /// ubiquity identity token classes and custom `NSCoding` test tokens decode cleanly without deprecation warnings.
    public static func unarchiveToken(_ data: Data) -> NSObject? {
        do {
            let unarchiver = try NSKeyedUnarchiver(forReadingFrom: data)
            unarchiver.requiresSecureCoding = false
            unarchiver.decodingFailurePolicy = .setErrorAndReturn
            defer { unarchiver.finishDecoding() }
            return try unarchiver.decodeTopLevelObject(forKey: NSKeyedArchiveRootObjectKey) as? NSObject
        } catch {
            return nil
        }
    }

    /// Returns whether two optional archived ubiquity identity tokens represent the same iCloud account.
    /// Falls back to byte equality only when unarchiving fails (e.g. synthetic non-archive bytes in legacy tests).
    public static func tokensEqual(_ lhs: Data?, _ rhs: Data?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil):
            true
        case (nil, _), (_, nil):
            false
        case let (left?, right?):
            if let leftObj = unarchiveToken(left), let rightObj = unarchiveToken(right) {
                leftObj.isEqual(rightObj)
            } else {
                left == right
            }
        }
    }
}

/// `Local/state.json`: which data area this device uses (its kind, identity, optional archived ubiquity token)
/// and the format it holds.
public struct DataAreaState: Codable, Equatable, Sendable {
    public var kind: DataAreaKind
    public var identity: String
    public var formatVersion: Int
    /// Archived `FileManager.ubiquityIdentityToken` when `kind == .iCloud` (optional for backward compatibility
    /// with earlier `state.json` files lacking the field).
    public var ubiquityIdentityToken: Data?

    public init(kind: DataAreaKind, identity: String, formatVersion: Int, ubiquityIdentityToken: Data? = nil) {
        self.kind = kind
        self.identity = identity
        self.formatVersion = formatVersion
        self.ubiquityIdentityToken = ubiquityIdentityToken
    }

    /// Whether `self` and `other` refer to the same data-area account (comparing unarchived ubiquity tokens via
    /// `isEqual` when both are `.iCloud` and carry archived tokens, falling back to `identity` otherwise).
    public func sameAccount(as other: DataAreaState) -> Bool {
        guard kind == other.kind else { return false }
        if kind == .local { return true }
        if let lhsToken = ubiquityIdentityToken, let rhsToken = other.ubiquityIdentityToken {
            return DataAreaAccountIdentity.tokensEqual(lhsToken, rhsToken)
        }
        return identity == other.identity
    }

    /// The state in `url`; nil when there is none. One that cannot be decoded is moved aside first, as
    /// `state.json.corrupt-<milliseconds>-<random>` beside it (never written over), and read as none.
    public static func read(_ url: URL) -> DataAreaState? {
        let manager = FileManager.default
        guard manager.fileExists(atPath: url.path) else { return nil }
        guard let data = try? Data(contentsOf: url) else {
            Logger.database.errorFile("[DataArea] cannot read \(url.lastPathComponent) now")
            return nil
        }
        if let state = try? JSONDecoder().decode(DataAreaState.self, from: data) { return state }
        let aside = LocalStateFiles.asideURL(for: url)
        do {
            try manager.moveItem(at: url, to: aside)
            Logger.database.errorFile("[DataArea] \(url.lastPathComponent) cannot be decoded, moved aside as \(aside.lastPathComponent)")
        } catch {
            Logger.database.errorFile("[DataArea] \(url.lastPathComponent) cannot be decoded nor moved aside: \(error.logCode)")
        }
        return nil
    }

    public func write(to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try LocalStateFiles.encoded(self).write(to: url, options: .atomic)
    }
}

/// The data area this device used before and the one it uses now differ: the iCloud account changed or signed out, or
/// sync was switched. Reported (`DataAreaSetup.rootDidChange`); the index (commit 4) and the switch (commit 6) act on it.
public struct DataAreaRootChange: Equatable, Sendable {
    public let previous: DataAreaState
    public let current: DataAreaState

    public init(previous: DataAreaState, current: DataAreaState) {
        self.previous = previous
        self.current = current
    }
}

/// What the choice of the data area depends on.
public struct DataAreaEnvironment: Equatable, Sendable {
    /// The iCloud container (`url(forUbiquityContainerIdentifier:)`); nil without iCloud Drive for the app.
    public var ubiquityContainer: URL?
    /// The iCloud account's identity token, archived; nil when signed out.
    public var ubiquityIdentityToken: Data?
    /// The user's sync setting (`SyncSettings.syncEnabledDefaultsKey`): on in 5.x → iCloud, off → this device only.
    public var syncEnabled: Bool
    public var isDebug: Bool

    public init(ubiquityContainer: URL?, ubiquityIdentityToken: Data?, syncEnabled: Bool, isDebug: Bool) {
        self.ubiquityContainer = ubiquityContainer
        self.ubiquityIdentityToken = ubiquityIdentityToken
        self.syncEnabled = syncEnabled
        self.isDebug = isDebug
    }

    #if DEBUG
        public static let isDebugBuild = true
    #else
        public static let isDebugBuild = false
    #endif

    /// The environment now. The container's URL is computed off the main thread (it can take a while, Apple's docs say
    /// never on the main thread): from the main thread this waits for `DataAreaQueue.shared`. Tests pass the token and
    /// the container lookups.
    public static func current(
        containerIdentifier: String,
        syncEnabled: Bool = SyncSettings.isSyncEnabled,
        isDebug: Bool = isDebugBuild,
        identityToken: () -> Data? = archivedIdentityToken,
        containerURL: (String) -> URL? = { FileManager.default.url(forUbiquityContainerIdentifier: $0) },
    ) -> DataAreaEnvironment {
        let token = identityToken()
        let container: URL? = token == nil ? nil : try? DataAreaQueue.offMain("look up the iCloud container") {
            containerURL(containerIdentifier)
        }
        return DataAreaEnvironment(ubiquityContainer: container, ubiquityIdentityToken: token, syncEnabled: syncEnabled, isDebug: isDebug)
    }

    /// The iCloud account's identity token (`FileManager.ubiquityIdentityToken`), archived; nil when signed out.
    public static func archivedIdentityToken() -> Data? {
        FileManager.default.ubiquityIdentityToken.flatMap { try? NSKeyedArchiver.archivedData(withRootObject: $0, requiringSecureCoding: false) }
    }
}

/// Which data area (mapping, question 3, as Ato decided): iCloud when it is available (signed in, the container there)
/// and the user's sync setting is on; this device otherwise (a 5.x user who kept sync off stays local; a new install is
/// asked by the onboarding as today, off by default).
public enum DataAreaChooser {
    public static func choose(
        _ environment: DataAreaEnvironment, directories: LocalDirectories, versions: any DataAreaVersionProvider = FileVersionProvider(),
    ) -> any DataArea {
        if environment.syncEnabled, let container = environment.ubiquityContainer, let token = environment.ubiquityIdentityToken {
            let root = container.appendingPathComponent(DataAreaLayout.iCloudFolderName(isDebug: environment.isDebug), isDirectory: true)
            return ICloudDataArea(rootURL: root, identity: identity(token: token), versions: versions)
        }
        return LocalDataArea(rootURL: directories.localData, versions: versions)
    }
}

/// `format.json` at the data area's root: `{"version":1}`, written the first time. A newer version (or one that cannot be
/// read) makes the data area read-only for this app (`DataAreaAccess.readOnly`), reported, nothing written.
public enum DataAreaFormat {
    public static let fileName = "format.json"
    public static let currentVersion = 1

    struct File: Codable { var version: Int }

    /// Reads the data area's format, writing `format.json` when there is none, and sets `area.access`. Returns the access
    /// and the format version found (the current one when it was written now, or could not be downloaded in time).
    @discardableResult
    public static func prepare(_ area: any DataArea, downloadWait: TimeInterval = 5) -> (access: DataAreaAccess, version: Int) {
        let url = area.formatURL
        var status = area.status(of: url)
        if status == .notDownloaded {
            try? area.startDownloading(url)
            let deadline = Date().addingTimeInterval(downloadWait)
            while status == .notDownloaded, Date() < deadline {
                Thread.sleep(forTimeInterval: 0.1)
                status = area.status(of: url)
            }
        }
        let access: DataAreaAccess
        var version = currentVersion
        switch status {
        case .missing:
            area.access = .readWrite
            do {
                try DataAreaFiles.writeSmallFile(LocalStateFiles.encoded(File(version: currentVersion)), to: url)
                Logger.database.infoFile("[DataArea] wrote \(fileName) (version \(currentVersion)) in the \(area.kind.rawValue) data area")
            } catch {
                Logger.database.errorFile("[DataArea] cannot write \(fileName): \(error.logCode)")
            }
            access = .readWrite
        case .notDownloaded:
            // Not here in time (offline, say): the data area is taken as this version, and format.json is not written.
            Logger.database.errorFile("[DataArea] \(fileName) is not downloaded yet; taken as version \(currentVersion)")
            access = .readWrite
        case .downloaded:
            do {
                let found = try JSONDecoder().decode(File.self, from: DataAreaFiles.read(url)).version
                version = found
                access = found > currentVersion ? .readOnly(formatVersion: found) : .readWrite
            } catch {
                Logger.database.errorFile("[DataArea] \(fileName) cannot be read, the data area is read only: \(error.logCode)")
                access = .readOnly(formatVersion: nil)
            }
        }
        area.access = access
        if case let .readOnly(found) = access {
            Logger.database.errorFile("[DataArea] the data area holds format \(found.map(String.init) ?? "unknown"), newer than \(currentVersion): read only, nothing is written")
        }
        return (access, version)
    }
}

/// Opening the data area at launch, with the 6.0 path on, before any package is touched.
public enum DataAreaSetup {
    /// Posted (object: `DataAreaRootChange`) when the data area differs from the one this device used before (from a
    /// background queue).
    public static let rootDidChange = Notification.Name("wiki.qaq.flowdown.dataArea.rootDidChange")
    /// Posted (object: the data area) when the data area is read only (a newer format).
    public static let readOnly = Notification.Name("wiki.qaq.flowdown.dataArea.readOnly")

    public struct Result: Sendable {
        public let area: any DataArea
        public let state: DataAreaState
        /// The data area this device used before, when it differs.
        public let rootChange: DataAreaRootChange?
        public let moved: StepTwoFiles.Report

        public init(
            area: any DataArea,
            state: DataAreaState,
            rootChange: DataAreaRootChange?,
            moved: StepTwoFiles.Report,
        ) {
            self.area = area
            self.state = state
            self.rootChange = rootChange
            self.moved = moved
        }
    }

    /// In order: the local folders; the local state step 2 kept in its root and packages (reply drafts, the list of
    /// deletions) moved to `Local/`; the data area chosen, its format read (written the first time), its folders made;
    /// step 2's packages moved (or merged) into it; `state.json` written and a change of data area reported. Off the
    /// main thread (from it, this waits). `recordsMove`: at a launch, where iCloud can be open for the first time with
    /// everything made until now still on this device (`ICloudMoveRecord`); a switch moves it itself.
    public static func run(
        environment: DataAreaEnvironment, directories: LocalDirectories, versions: any DataAreaVersionProvider = FileVersionProvider(),
        post: Bool = true, formatDownloadWait: TimeInterval = 5, recordsMove: Bool = false,
    ) throws -> Result {
        try DataAreaQueue.offMain("set up the data area") {
            try directories.prepare()
            SharedLocalStorageMigrator.migrateLocalDataIfNeeded(from: directories.legacyLocalData, to: directories.localData)
            var moved = StepTwoFiles.moveLocalState(from: directories.legacyConversationsRoot, to: directories)
            let previous = DataAreaState.read(directories.state)
            let chosen = DataAreaChooser.choose(environment, directories: directories, versions: versions)
            let activeToken = chosen.kind == .iCloud ? environment.ubiquityIdentityToken : nil
            let candidateState = DataAreaState(
                kind: chosen.kind,
                identity: chosen.identity,
                formatVersion: DataAreaFormat.currentVersion,
                ubiquityIdentityToken: activeToken,
            )
            let area: any DataArea
            if let previous,
               previous.kind == .iCloud,
               chosen.kind == .iCloud,
               previous.sameAccount(as: candidateState),
               previous.identity != chosen.identity
            {
                // Same iCloud account whose archived token bytes changed (e.g. after an OS upgrade): preserve
                // `previous.identity` so `Index/<identity>/index.sqlite` is not needlessly rebuilt while refreshing
                // `ubiquityIdentityToken` in `state.json`.
                area = ICloudDataArea(rootURL: chosen.rootURL, identity: previous.identity, versions: versions)
            } else {
                area = chosen
            }
            let format = DataAreaFormat.prepare(area, downloadWait: formatDownloadWait)
            if !format.access.isReadOnly {
                let folders = [area.conversationsURL, area.deletedURL] + SmallFileKind.allCases.map { $0.folderURL(in: area) }
                for folder in folders where area.status(of: folder) == .missing {
                    try DataAreaFiles.writing(folder) { try FileManager.default.createDirectory(at: $0, withIntermediateDirectories: true) }
                }
            }
            DataAreaRegistry.register(area)
            DataAreaRegistry.registerLocalState(directories.local, forConversationsRoot: area.conversationsURL)
            DataAreaRegistry.registerLocalState(directories.local, forConversationsRoot: directories.legacyConversationsRoot)
            DataAreaRegistry.registerIndexDirectory(directories.index, forConversationsRoot: area.conversationsURL)
            moved.add(StepTwoFiles.movePackages(from: directories.legacyConversationsRoot, into: area))

            let state = DataAreaState(
                kind: area.kind,
                identity: area.identity,
                formatVersion: format.version,
                ubiquityIdentityToken: activeToken,
            )
            var isMoveRecorded = true
            var recordBefore: ICloudMoveRecord?
            if area.kind == .local {
                // Once sync is turned off, what was waiting for iCloud is shown on this device again, and moved with everything else
                // the next time. Done here because the app may have been closed right after the choice was stored.
                let left = previous.flatMap { $0.kind == .iCloud && !environment.syncEnabled ? $0 : nil }
                do {
                    recordBefore = try ICloudMoveStore.localIsInUse(after: left, at: ICloudMoveStore.fileURL(in: directories.local))
                } catch {
                    Logger.database.errorFile("[DataArea] cannot remove what had to be moved into iCloud: \(error.logCode)")
                }
            }
            if recordsMove, previous?.kind == .local, area.kind == .iCloud {
                do {
                    try ICloudMoveStore.begin(
                        from: LocalDataArea(rootURL: directories.localData, versions: versions),
                        to: area.identity, token: activeToken, at: ICloudMoveStore.fileURL(in: directories.local),
                    )
                } catch {
                    // `state.json` goes on naming the data area on this device, so that the next launch tries again.
                    isMoveRecorded = false
                    Logger.database.errorFile("[DataArea] cannot record what has to be moved into iCloud: \(error.logCode)")
                }
            }
            if previous != state, isMoveRecorded {
                do {
                    try state.write(to: directories.state)
                } catch {
                    // The iCloud data area stays in use.
                    if let recordBefore {
                        do {
                            try ICloudMoveStore.restore(recordBefore, at: ICloudMoveStore.fileURL(in: directories.local))
                        } catch {
                            Logger.database.errorFile("[DataArea] cannot restore what has to be moved into iCloud: \(error.logCode)")
                        }
                    }
                    throw error
                }
            }
            let change = previous.flatMap { $0.sameAccount(as: state) ? nil : DataAreaRootChange(previous: $0, current: state) }
            SyncLog.started(area: area, environment: environment, was: change?.previous)
            if post {
                // Posted from a queue of their own: an observer on the main queue must not wait for a main thread that
                // waits for this setup.
                let readOnlyArea = format.access.isReadOnly ? area : nil
                DispatchQueue.global(qos: .userInitiated).async {
                    if let change { NotificationCenter.default.post(name: rootDidChange, object: change) }
                    if let readOnlyArea { NotificationCenter.default.post(name: readOnly, object: readOnlyArea) }
                }
            }
            return Result(area: area, state: state, rootChange: change, moved: moved)
        }
    }
}

enum LocalStateFiles {
    /// `<name>.corrupt-<milliseconds>-<random>` beside `url`.
    static func asideURL(for url: URL) -> URL {
        let stamp = "\(ConversationTimestamp.milliseconds(of: Date()))-\(UUID().uuidString.prefix(8).lowercased())"
        return url.deletingLastPathComponent().appendingPathComponent("\(url.lastPathComponent).corrupt-\(stamp)", isDirectory: false)
    }

    static func encoded(_ value: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }
}

/// Lossless, idempotent, crash-safe one-time migrator moving private app-container local storage
/// (`Application Support/FlowDown/LocalData` and `Documents/Models.Local`) into the shared App Group container
/// (`<group>/FlowDown/LocalData` and `<group>/FlowDown/Models.Local`) so `FlowDownFileProvider` can access them.
public enum SharedLocalStorageMigrator {
    public struct LocalDataMigrationReport: Equatable, Sendable {
        public var itemsMoved = 0
        public var packagesMerged = 0
        public var itemsSkipped = 0
        public var errors = 0

        public init() {}
    }

    public struct LocalModelsMigrationReport: Equatable, Sendable {
        public var foldersMoved = 0
        public var foldersRenamedOnCollision = 0
        public var errors = 0

        public init() {}
    }

    /// Recursively migrates `legacyRoot` into `sharedRoot` without losing or overwriting newer data.
    ///
    /// - `.fdconv` packages are treated atomically as whole package units (merged via `ConversationPackage.write`
    ///   when the same conversation already exists at destination, or placed beside it on session mismatch).
    /// - `format.json` preserves the higher format version when both exist.
    /// - Small files (`.fdmodel`, `.fdmcp`, `.fdtemplate`, `.fdmm`) keep the higher `effectiveModifiedMs`.
    /// - `Deleted/` markers preserve the higher `deletedAt` timestamp.
    /// - Empty legacy directories are removed only after every child is verified at destination.
    /// - Never marks `sharedRoot` excluded from backups (`LocalData/` stays in device backups).
    @discardableResult
    public static func migrateLocalDataIfNeeded(
        from legacyRoot: URL,
        to sharedRoot: URL,
        fileManager: FileManager = .default,
    ) -> LocalDataMigrationReport {
        var report = LocalDataMigrationReport()
        guard !isSameLocation(legacyRoot, sharedRoot) else { return report }

        var isLegacyDir: ObjCBool = false
        guard fileManager.fileExists(atPath: legacyRoot.path, isDirectory: &isLegacyDir), isLegacyDir.boolValue else {
            return report
        }

        // Refuse to write into a shared root whose existing `format.json` is unreadable or newer than this app.
        if isSharedRootReadOnly(sharedRoot, fileManager: fileManager) {
            Logger.database.errorFile("[Migration] shared LocalData at \(sharedRoot.path) is read-only; keeping legacy LocalData intact")
            return report
        }

        guard let topEntries = try? fileManager.contentsOfDirectory(at: legacyRoot, includingPropertiesForKeys: nil, options: []) else {
            return report
        }
        if topEntries.isEmpty {
            _ = rmdir(legacyRoot.path)
            return report
        }

        do {
            try fileManager.createDirectory(at: sharedRoot, withIntermediateDirectories: true)
        } catch {
            Logger.database.errorFile("[Migration] cannot create shared LocalData directory at \(sharedRoot.path): \(error.logCode)")
            report.errors += 1
            return report
        }

        migrateLocalDataDirectory(
            from: legacyRoot,
            to: sharedRoot,
            relativePrefix: "",
            fileManager: fileManager,
            report: &report,
        )
        _ = rmdir(legacyRoot.path)

        if report.itemsMoved > 0 || report.packagesMerged > 0 || report.errors > 0 {
            Logger.database.infoFile(
                "[Migration] shared LocalData migration: moved=\(report.itemsMoved), merged=\(report.packagesMerged), skipped=\(report.itemsSkipped), errors=\(report.errors)",
            )
        }
        return report
    }

    /// Atomically moves each local model folder from `legacyDir` (`Documents/Models.Local`) into `sharedDir`
    /// (`<group>/FlowDown/Models.Local`). On folder-name collision, picks a non-colliding sibling name so neither
    /// model is overwritten or deleted. Removes `legacyDir` only when completely empty.
    @discardableResult
    public static func migrateLocalModelsIfNeeded(
        from legacyDir: URL,
        to sharedDir: URL,
        fileManager: FileManager = .default,
    ) -> LocalModelsMigrationReport {
        var report = LocalModelsMigrationReport()
        guard !isSameLocation(legacyDir, sharedDir) else { return report }

        var isLegacyDir: ObjCBool = false
        guard fileManager.fileExists(atPath: legacyDir.path, isDirectory: &isLegacyDir), isLegacyDir.boolValue else {
            return report
        }

        guard let entries = try? fileManager.contentsOfDirectory(at: legacyDir, includingPropertiesForKeys: nil, options: []) else {
            return report
        }
        if entries.isEmpty {
            _ = rmdir(legacyDir.path)
            return report
        }

        do {
            try fileManager.createDirectory(at: sharedDir, withIntermediateDirectories: true)
        } catch {
            Logger.database.errorFile("[Migration] cannot create shared Models.Local directory at \(sharedDir.path): \(error.logCode)")
            report.errors += 1
            return report
        }

        for source in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let name = source.lastPathComponent
            if name == ".DS_Store" {
                try? fileManager.removeItem(at: source)
                continue
            }
            let preferredDest = sharedDir.appendingPathComponent(name)
            let targetDest: URL
            let collided: Bool
            if fileManager.fileExists(atPath: preferredDest.path) {
                targetDest = nonCollidingSiblingURL(for: preferredDest, fileManager: fileManager)
                collided = true
            } else {
                targetDest = preferredDest
                collided = false
            }
            do {
                try atomicMove(from: source, to: targetDest, fileManager: fileManager)
                report.foldersMoved += 1
                if collided { report.foldersRenamedOnCollision += 1 }
            } catch {
                Logger.database.errorFile("[Migration] cannot move local model \(SyncLog.file(name)) to \(SyncLog.file(targetDest.lastPathComponent)): \(error.logCode)")
                report.errors += 1
            }
        }

        // Remove `legacyDir` only when completely empty (POSIX `rmdir` refuses non-empty dirs).
        if ((try? fileManager.contentsOfDirectory(atPath: legacyDir.path)) ?? ["non-empty"]).isEmpty {
            _ = rmdir(legacyDir.path)
        }

        if report.foldersMoved > 0 || report.errors > 0 {
            Logger.database.infoFile(
                "[Migration] shared Models.Local migration: moved=\(report.foldersMoved), renamedOnCollision=\(report.foldersRenamedOnCollision), errors=\(report.errors)",
            )
        }
        return report
    }

    // MARK: Internals

    private static func isSameLocation(_ lhs: URL, _ rhs: URL) -> Bool {
        if lhs.standardizedFileURL.path == rhs.standardizedFileURL.path { return true }
        return lhs.standardizedFileURL.resolvingSymlinksInPath().path == rhs.standardizedFileURL.resolvingSymlinksInPath().path
    }

    private static func isSharedRootReadOnly(_ sharedRoot: URL, fileManager: FileManager) -> Bool {
        let formatURL = sharedRoot.appendingPathComponent(DataAreaFormat.fileName, isDirectory: false)
        guard fileManager.fileExists(atPath: formatURL.path) else { return false }
        guard let data = try? Data(contentsOf: formatURL),
              let decoded = try? JSONDecoder().decode(DataAreaFormat.File.self, from: data)
        else { return true }
        return decoded.version > DataAreaFormat.currentVersion
    }

    private static func migrateLocalDataDirectory(
        from sourceDir: URL,
        to destDir: URL,
        relativePrefix: String,
        fileManager: FileManager,
        report: inout LocalDataMigrationReport,
    ) {
        guard let children = try? fileManager.contentsOfDirectory(
            at: sourceDir,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [],
        ) else {
            report.errors += 1
            return
        }

        for source in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let name = source.lastPathComponent
            if name == ".DS_Store" {
                try? fileManager.removeItem(at: source)
                continue
            }
            // Skip stray hidden dotfiles (never pollute the shared data area with hidden files).
            if name.hasPrefix(".") {
                report.itemsSkipped += 1
                continue
            }

            let relPath = relativePrefix.isEmpty ? name : "\(relativePrefix)/\(name)"
            let dest = destDir.appendingPathComponent(name)
            var isDir: ObjCBool = false
            let exists = fileManager.fileExists(atPath: source.path, isDirectory: &isDir)
            guard exists else { continue }

            let isPackage = isDir.boolValue && source.pathExtension.lowercased() == ConversationFileFormat.packageExtension
            if isPackage {
                migrateConversationPackage(from: source, to: dest, fileManager: fileManager, report: &report)
            } else if isDir.boolValue {
                do {
                    try fileManager.createDirectory(at: dest, withIntermediateDirectories: true)
                } catch {
                    Logger.database.errorFile("[Migration] cannot create directory \(SyncLog.file(relPath)): \(error.logCode)")
                    report.errors += 1
                    continue
                }
                migrateLocalDataDirectory(
                    from: source,
                    to: dest,
                    relativePrefix: relPath,
                    fileManager: fileManager,
                    report: &report,
                )
                _ = rmdir(source.path)
            } else {
                migrateFile(from: source, to: dest, relativePath: relPath, fileManager: fileManager, report: &report)
            }
        }
    }

    private static func migrateConversationPackage(
        from source: URL,
        to dest: URL,
        fileManager: FileManager,
        report: inout LocalDataMigrationReport,
    ) {
        if !fileManager.fileExists(atPath: dest.path) {
            do {
                try atomicMove(from: source, to: dest, fileManager: fileManager)
                report.itemsMoved += 1
            } catch {
                Logger.database.errorFile("[Migration] cannot move package \(SyncLog.package(source)): \(error.logCode)")
                report.errors += 1
            }
            return
        }

        // Destination already exists (e.g. crash-resumed run or both sides have data): never lose newer data.
        if directoriesAreByteIdentical(source, dest, fileManager: fileManager) {
            do {
                try fileManager.removeItem(at: source)
                report.itemsSkipped += 1
            } catch {
                report.errors += 1
            }
            return
        }

        // Attempt lossless union merge if both packages belong to the same conversation and carry only standard files.
        if !packageHasExtraFiles(source, fileManager: fileManager),
           let sourceContents = try? ConversationPackage.read(package: source)
        {
            do {
                try ConversationPackage.write(jsonl: sourceContents.jsonl, attachments: sourceContents.attachments, to: dest)
                try ConversationPackage.mergeFiles(from: source, into: dest, preserveConflicts: true)
                try fileManager.removeItem(at: source)
                report.packagesMerged += 1
                return
            } catch ConversationPackage.WriteError.sessionMismatch {
                // Distinct conversation IDs collided on path: preserve both losslessly as siblings below.
            } catch {
                Logger.database.errorFile("[Migration] cannot merge package \(SyncLog.package(source)), preserving sibling: \(error.logCode)")
            }
        }

        // Fallback: preserve the source package beside destination under a non-colliding sibling name.
        let sibling = nonCollidingSiblingURL(for: dest, fileManager: fileManager)
        do {
            try atomicMove(from: source, to: sibling, fileManager: fileManager)
            report.itemsMoved += 1
        } catch {
            Logger.database.errorFile("[Migration] cannot preserve colliding package \(SyncLog.package(source)): \(error.logCode)")
            report.errors += 1
        }
    }

    private static func migrateFile(
        from source: URL,
        to dest: URL,
        relativePath: String,
        fileManager: FileManager,
        report: inout LocalDataMigrationReport,
    ) {
        if !fileManager.fileExists(atPath: dest.path) {
            do {
                try atomicMove(from: source, to: dest, fileManager: fileManager)
                report.itemsMoved += 1
            } catch {
                Logger.database.errorFile("[Migration] cannot move file \(SyncLog.file(relativePath)): \(error.logCode)")
                report.errors += 1
            }
            return
        }

        guard let sourceData = try? Data(contentsOf: source),
              let destData = try? Data(contentsOf: dest)
        else {
            report.errors += 1
            return
        }

        if sourceData == destData {
            do {
                try fileManager.removeItem(at: source)
                report.itemsSkipped += 1
            } catch {
                report.errors += 1
            }
            return
        }

        // 1. `format.json`: always keep the higher format version.
        if relativePath == DataAreaFormat.fileName {
            let sourceVersion = (try? JSONDecoder().decode(DataAreaFormat.File.self, from: sourceData))?.version
            let destVersion = (try? JSONDecoder().decode(DataAreaFormat.File.self, from: destData))?.version
            if let sourceVersion, let destVersion {
                do {
                    if sourceVersion > destVersion {
                        try sourceData.write(to: dest, options: .atomic)
                        report.itemsMoved += 1
                    } else {
                        report.itemsSkipped += 1
                    }
                    try fileManager.removeItem(at: source)
                } catch {
                    report.errors += 1
                }
            } else {
                // One side is unreadable: leave source untouched so nothing is lost.
                report.itemsSkipped += 1
            }
            return
        }

        // 2. `Deleted/` markers: keep the newer `deletedAt` timestamp (or small-file tombstone).
        if relativePath.hasPrefix("\(DataAreaLayout.deleted)/") {
            let fileName = source.lastPathComponent
            if SmallFileKind.parseMarkerName(fileName) != nil {
                do {
                    try fileManager.removeItem(at: source)
                    report.itemsSkipped += 1
                } catch {
                    report.errors += 1
                }
                return
            }
            if ConversationDeletion.isValidMarkerConversationId(fileName) {
                let sourceAt = ConversationDeletion.deletedAt(markerData: sourceData)
                let destAt = ConversationDeletion.deletedAt(markerData: destData)
                do {
                    if sourceAt > destAt {
                        try sourceData.write(to: dest, options: .atomic)
                        report.itemsMoved += 1
                    } else {
                        report.itemsSkipped += 1
                    }
                    try fileManager.removeItem(at: source)
                } catch {
                    report.errors += 1
                }
                return
            }
        }

        // 3. Small files (`Models/*.fdmodel`, `MCP/*.fdmcp`, `Templates/*.fdtemplate`, `ManagedModels/*.fdmm`): keep newer `effectiveModifiedMs`.
        if let sourceMs = SmallFileKind(fileExtension: source.pathExtension)?.modifiedMs(of: sourceData),
           let destMs = SmallFileKind(fileExtension: dest.pathExtension)?.modifiedMs(of: destData)
        {
            do {
                if sourceMs > destMs {
                    try sourceData.write(to: dest, options: .atomic)
                    report.itemsMoved += 1
                } else {
                    report.itemsSkipped += 1
                }
                try fileManager.removeItem(at: source)
            } catch {
                report.errors += 1
            }
            return
        }

        // 4. Any other differing file: preserve both losslessly using a non-colliding sibling name.
        let sibling = nonCollidingSiblingURL(for: dest, fileManager: fileManager)
        do {
            try atomicMove(from: source, to: sibling, fileManager: fileManager)
            report.itemsMoved += 1
        } catch {
            Logger.database.errorFile("[Migration] cannot preserve colliding file \(SyncLog.file(relativePath)): \(error.logCode)")
            report.errors += 1
        }
    }

    private static func packageHasExtraFiles(_ package: URL, fileManager: FileManager) -> Bool {
        guard let names = try? fileManager.contentsOfDirectory(atPath: package.path) else { return true }
        let allowed = [
            ConversationFileFormat.jsonlFileName,
            ConversationFileFormat.attachmentsDirectoryName,
            ConversationFileFormat.filesDirectoryName,
        ]
        for name in names where !name.hasPrefix(".") {
            if !allowed.contains(name) {
                return true
            }
        }
        return false
    }

    private static func directoriesAreByteIdentical(_ lhs: URL, _ rhs: URL, fileManager: FileManager) -> Bool {
        guard let lhsEntries = relativeDirectoryEntries(in: lhs, fileManager: fileManager),
              let rhsEntries = relativeDirectoryEntries(in: rhs, fileManager: fileManager),
              lhsEntries.directories == rhsEntries.directories,
              lhsEntries.files.count == rhsEntries.files.count
        else { return false }
        for (rel, lhsURL) in lhsEntries.files {
            guard let rhsURL = rhsEntries.files[rel],
                  (try? ConversationAttachmentFile.filesHaveEqualContent(lhsURL, rhsURL)) == true
            else { return false }
        }
        return true
    }

    private static func relativeDirectoryEntries(
        in directory: URL,
        fileManager: FileManager,
    ) -> (files: [String: URL], directories: Set<String>)? {
        guard let subpaths = try? fileManager.subpathsOfDirectory(atPath: directory.path) else { return nil }
        var files: [String: URL] = [:]
        var directories: Set<String> = []
        for sub in subpaths {
            let url = directory.appendingPathComponent(sub)
            var isDir: ObjCBool = false
            guard fileManager.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                directories.insert(sub)
            } else {
                files[sub] = url
            }
        }
        return (files, directories)
    }

    /// Moves `source` to `destination` atomically. Falls back to copy-to-volume-staging -> verify -> move -> remove
    /// source if `moveItem` fails (for example across different mount points/volumes).
    static func atomicMove(from source: URL, to destination: URL, fileManager: FileManager = .default) throws {
        let parent = destination.deletingLastPathComponent()
        try fileManager.createDirectory(at: parent, withIntermediateDirectories: true)
        do {
            try fileManager.moveItem(at: source, to: destination)
            return
        } catch {
            // If destination now exists, do not overwrite it.
            if fileManager.fileExists(atPath: destination.path) { throw error }
            // Fallback: copy into a volume-local item replacement folder outside the data area, verify, rename, then remove source.
            let stagingRoot = try fileManager.url(
                for: .itemReplacementDirectory,
                in: .userDomainMask,
                appropriateFor: destination,
                create: true,
            )
            defer { try? fileManager.removeItem(at: stagingRoot) }
            let staged = stagingRoot.appendingPathComponent(destination.lastPathComponent)
            try fileManager.copyItem(at: source, to: staged)
            guard verifyCopyCompleteness(source: source, copy: staged, fileManager: fileManager) else {
                throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: destination.path])
            }
            try fileManager.moveItem(at: staged, to: destination)
            try fileManager.removeItem(at: source)
        }
    }

    private static func verifyCopyCompleteness(source: URL, copy: URL, fileManager: FileManager) -> Bool {
        var isDir: ObjCBool = false
        guard fileManager.fileExists(atPath: source.path, isDirectory: &isDir) else { return false }
        if !isDir.boolValue {
            let srcSize = (try? fileManager.attributesOfItem(atPath: source.path)[.size] as? NSNumber)?.int64Value
            let dstSize = (try? fileManager.attributesOfItem(atPath: copy.path)[.size] as? NSNumber)?.int64Value
            return srcSize != nil && srcSize == dstSize
        }
        guard let srcEntries = relativeDirectoryEntries(in: source, fileManager: fileManager),
              let dstEntries = relativeDirectoryEntries(in: copy, fileManager: fileManager),
              srcEntries.directories == dstEntries.directories,
              srcEntries.files.count == dstEntries.files.count
        else { return false }
        for (rel, srcFile) in srcEntries.files {
            guard let dstFile = dstEntries.files[rel] else { return false }
            let srcSize = (try? fileManager.attributesOfItem(atPath: srcFile.path)[.size] as? NSNumber)?.int64Value
            let dstSize = (try? fileManager.attributesOfItem(atPath: dstFile.path)[.size] as? NSNumber)?.int64Value
            if srcSize == nil || srcSize != dstSize { return false }
        }
        return true
    }

    private static func nonCollidingSiblingURL(for url: URL, fileManager: FileManager) -> URL {
        let parent = url.deletingLastPathComponent()
        let ext = url.pathExtension
        let stem = ext.isEmpty ? url.lastPathComponent : url.deletingPathExtension().lastPathComponent
        var index = 1
        while true {
            let suffix = index == 1 ? "-migrated" : "-migrated-\(index)"
            let candidateName = ext.isEmpty ? "\(stem)\(suffix)" : "\(stem)\(suffix).\(ext)"
            let candidate = parent.appendingPathComponent(candidateName)
            if !fileManager.fileExists(atPath: candidate.path) {
                return candidate
            }
            index += 1
        }
    }
}
