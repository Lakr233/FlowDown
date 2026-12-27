import Foundation
import ScriptRuntime
import Storage
import UniformTypeIdentifiers

/// Read-only functions on the `Chat` global that inspect the current conversation's `files/` directory
/// (`<conv>.fdconv/files/`). Available on every device (iPhone, iPad, and Mac Catalyst), sharing the per-run
/// 10-picture budget and notes collector with `ScriptFileAPI`.
///
/// Every message is fixed English, like everything else only the model reads.
final class ScriptChatFolderAPI: @unchecked Sendable {
    static let scope = ScriptFileAPI.Scope.conversationFolder
    static let defaultDownloadTimeout: TimeInterval = 10
    static let defaultPollInterval: TimeInterval = 0.1

    static var noFolderMessage: String { scope.noFolderMessage }
    static var relativePathMessage: String { scope.relativePathMessage }
    static var outsideMessage: String { scope.outsideMessage }
    static var hiddenNameMessage: String { scope.hiddenNameMessage }

    static func downloadingMessage(for path: String) -> String {
        path.isEmpty
            ? "The conversation folder is still downloading from iCloud. Try again shortly."
            : "\(path) is still downloading from iCloud. Try again shortly."
    }

    private enum ResolvedTarget {
        case missingRoot(ScriptFileAPI.Location)
        case missingItem(ScriptFileAPI.Location)
        case ready(ScriptFileAPI.Location, realRoot: String)
    }

    private let resolveRoot: @Sendable () -> URL?
    let runState: ScriptFileRunState
    let downloadTimeout: TimeInterval
    let pollInterval: TimeInterval
    private let requestDownload: (@Sendable (URL) -> Void)?

    init(
        root: @escaping @Sendable () -> URL?,
        runState: ScriptFileRunState = ScriptFileRunState(),
        downloadTimeout: TimeInterval = defaultDownloadTimeout,
        pollInterval: TimeInterval = defaultPollInterval,
        requestDownload: (@Sendable (URL) -> Void)? = nil,
    ) {
        resolveRoot = root
        self.runState = runState
        self.downloadTimeout = downloadTimeout
        self.pollInterval = pollInterval
        self.requestDownload = requestDownload
    }

    var images: [ModelToolOutput.Attachment] { runState.images }
    var notes: [String] { runState.notes }

    var functions: [String: ScriptHostBlock] {
        [
            "listFiles": { call in
                self.respond {
                    try self.listFiles(call.arguments, timeRemaining: { call.timeRemaining }, shouldStop: { call.shouldStop })
                }
            },
            "readFile": { call in
                self.respond {
                    try self.readFile(call.arguments, timeRemaining: { call.timeRemaining }, shouldStop: { call.shouldStop })
                }
            },
            "readDocument": { call in
                self.respond {
                    try self.readDocument(call.arguments, timeRemaining: { call.timeRemaining }, shouldStop: { call.shouldStop })
                }
            },
            "readImage": { call in
                self.respond {
                    try self.readImage(call.arguments, timeRemaining: { call.timeRemaining }, shouldStop: { call.shouldStop })
                }
            },
        ]
    }

    private func respond(_ work: () throws -> Any) -> Any? {
        do {
            return try work()
        } catch {
            return error as NSError
        }
    }

    // MARK: Functions

    /// `Chat.listFiles(path)`: visible files and folders inside `<conv>.fdconv/files/<path>`.
    /// Returns `[]` when `files/` has not been created yet and `path` is root (`""`).
    func listFiles(
        _ arguments: [Any],
        timeRemaining: () -> TimeInterval = { .infinity },
        shouldStop: () -> Bool = { false },
    ) throws -> [[String: Any]] {
        let root = try requireRoot()
        let location = try parseLocation(arguments.first, in: root, allowsRoot: true)
        let resolved = try prepareTarget(location, in: root, timeRemaining: timeRemaining, shouldStop: shouldStop)
        let target: ScriptFileAPI.Location
        let realRoot: String
        switch resolved {
        case .missingRoot:
            if location.isRoot { return [] }
            throw Self.scope.notFound(location)
        case .missingItem:
            throw Self.scope.notFound(location)
        case let .ready(readyLocation, readyRealRoot):
            target = readyLocation
            realRoot = readyRealRoot
        }

        switch ScriptFileAPI.kind(of: target.url) {
        case nil:
            if location.isRoot { return [] }
            throw Self.scope.notFound(location)
        case .file:
            throw ScriptFileAPI.failure("\(Self.scope.describe(location)) is a file, not a folder.")
        case .folder:
            break
        }

        let items = try listDirectoryEntries(
            at: target.url,
            logicalURL: location.url,
            displayPath: location.path,
            timeRemaining: timeRemaining,
            shouldStop: shouldStop,
        )
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isPackageKey, .fileSizeKey, .contentModificationDateKey]
        return DataAreaItems.withoutMaterializing {
            items
                .filter { !ScriptFileAPI.isHidden($0.name) }
                .sorted { ScriptFileAPI.listingOrder($0.name, $1.name) }
                .map { item in
                    var entry: [String: Any] = ["name": item.name, "path": location.child(item.name)]
                    if item.isPlaceholder {
                        entry["type"] = "file"
                        let placeholderURL = target.url.appendingPathComponent(DataAreaItems.placeholderName(for: item.name), isDirectory: false)
                        if let modified = (try? placeholderURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate {
                            entry["modified"] = ConversationToolsShared.timestamp(modified)
                        }
                        return entry
                    }
                    var inspected = item.url
                    if ScriptFileAPI.isLink(inspected) {
                        guard let real = ScriptFileAPI.realPath(inspected.path), ScriptFileAPI.isInside(real, realRoot) else {
                            entry["type"] = "link"
                            return entry
                        }
                        inspected = URL(fileURLWithPath: real)
                    }
                    let values = try? inspected.resourceValues(forKeys: keys)
                    let isFolder = (values?.isDirectory ?? item.isDirectory) && !(values?.isPackage ?? false)
                    entry["type"] = isFolder ? "folder" : "file"
                    if !isFolder { entry["size"] = values?.fileSize ?? 0 }
                    if let modified = values?.contentModificationDate {
                        entry["modified"] = ConversationToolsShared.timestamp(modified)
                    }
                    return entry
                }
        }
    }

    /// `Chat.readFile(path, {startLine, lineCount})`: reads UTF-8 / UTF-16 text with line paging and 58 KB page budget.
    func readFile(
        _ arguments: [Any],
        timeRemaining: () -> TimeInterval = { .infinity },
        shouldStop: () -> Bool = { false },
    ) throws -> [String: Any] {
        let root = try requireRoot()
        let location = try parseLocation(arguments.first, in: root, allowsRoot: false)
        let options = try ScriptFileAPI.Options(arguments, at: 1, of: "readFile", allowing: ["startLine", "lineCount"])
        let window = try options.lineWindow()
        let target = try requireReadyTarget(location, in: root, timeRemaining: timeRemaining, shouldStop: shouldStop)
        _ = try ScriptFileAPI.regularFileSize(at: target.url, location: target, scope: Self.scope)
        let file = try readingCoordinated(target) { actual in
            try ScriptFileAPI.readTextFileAt(actual, location: target, scope: Self.scope)
        }
        return runState.remember(try ScriptFileAPI.lines(of: file.text, path: target.path, window: window))
    }

    /// `Chat.readDocument(path, {startLine, lineCount, startPage})`: reads PDF text/pages or plain text documents.
    func readDocument(
        _ arguments: [Any],
        timeRemaining: () -> TimeInterval = { .infinity },
        shouldStop: () -> Bool = { false },
    ) throws -> [String: Any] {
        let root = try requireRoot()
        let location = try parseLocation(arguments.first, in: root, allowsRoot: false)
        let options = try ScriptFileAPI.Options(arguments, at: 1, of: "readDocument", allowing: ["startLine", "lineCount", "startPage"])
        let window = try options.lineWindow()
        let startPage = try options.positiveInt("startPage") ?? 1
        let target = try requireReadyTarget(location, in: root, timeRemaining: timeRemaining, shouldStop: shouldStop)
        let type = UTType(filenameExtension: target.url.pathExtension)
        if ScriptFileAPI.kind(of: target.url) == .folder, type?.conforms(to: .package) == true {
            throw ScriptFileAPI.failure(ScriptFileAPI.unsupportedFormatMessage)
        }
        _ = try ScriptFileAPI.regularFileSize(at: target.url, location: target, scope: Self.scope)
        return try readingCoordinated(target) { actual in
            try ScriptFileAPI.readDocumentAt(
                actual,
                location: target,
                window: window,
                startPage: startPage,
                scope: Self.scope,
                runState: runState,
                shouldStop: shouldStop,
            )
        }
    }

    /// `Chat.readImage(path)`: attaches the picture to this tool result using the shared 10-picture run budget.
    func readImage(
        _ arguments: [Any],
        timeRemaining: () -> TimeInterval = { .infinity },
        shouldStop: () -> Bool = { false },
    ) throws -> [String: Any] {
        let root = try requireRoot()
        let location = try parseLocation(arguments.first, in: root, allowsRoot: false)
        let target = try requireReadyTarget(location, in: root, timeRemaining: timeRemaining, shouldStop: shouldStop)
        _ = try ScriptFileAPI.regularFileSize(at: target.url, location: target, scope: Self.scope)
        return try readingCoordinated(target) { actual in
            try ScriptFileAPI.readImageAt(actual, location: target, scope: Self.scope, runState: runState)
        }
    }

    // MARK: Resolution & Sandboxing

    private func requireRoot() throws -> URL {
        guard let root = resolveRoot() else { throw ScriptFileAPI.failure(Self.scope.noFolderMessage) }
        return root
    }

    private func parseLocation(_ value: Any?, in root: URL, allowsRoot: Bool) throws -> ScriptFileAPI.Location {
        let components = try ScriptFileAPI.parseRelativeComponents(value, allowsRoot: allowsRoot, scope: Self.scope)
        let url = components.reduce(root) { $0.appendingPathComponent($1) }
        guard ScriptFileAPI.isWithin(url, root: root) else { throw ScriptFileAPI.failure(Self.scope.outsideMessage) }
        return ScriptFileAPI.Location(path: components.joined(separator: "/"), components: components, url: url)
    }

    private func requireReadyTarget(
        _ location: ScriptFileAPI.Location,
        in root: URL,
        timeRemaining: () -> TimeInterval,
        shouldStop: () -> Bool,
    ) throws -> ScriptFileAPI.Location {
        switch try prepareTarget(location, in: root, timeRemaining: timeRemaining, shouldStop: shouldStop) {
        case .missingRoot, .missingItem:
            throw Self.scope.notFound(location)
        case let .ready(target, _):
            return target
        }
    }

    /// Ensures the conversation folder and every traversed component exist, are downloaded from iCloud if needed,
    /// and resolve strictly inside `<conv>.fdconv/files/`.
    private func prepareTarget(
        _ location: ScriptFileAPI.Location,
        in root: URL,
        timeRemaining: () -> TimeInterval,
        shouldStop: () -> Bool,
    ) throws -> ResolvedTarget {
        let rootStatus = try ensureDownloaded(
            logicalURL: root,
            probeURL: root,
            displayPath: "",
            timeRemaining: timeRemaining,
            shouldStop: shouldStop,
        )
        guard rootStatus == .downloaded else { return .missingRoot(location) }
        guard let realRoot = ScriptFileAPI.realPath(root.path) else { return .missingRoot(location) }
        guard !location.isRoot else {
            return .ready(
                ScriptFileAPI.Location(path: "", components: [], url: URL(fileURLWithPath: realRoot)),
                realRoot: realRoot,
            )
        }

        var currentReal = realRoot
        var currentLogical = root
        for (index, component) in location.components.enumerated() {
            if shouldStop() { throw ScriptConversationAPI.stoppedError }
            let prefixPath = location.components[...index].joined(separator: "/")
            let nextRealPath = (currentReal as NSString).appendingPathComponent(component)
            let nextRealURL = URL(fileURLWithPath: nextRealPath)
            let nextLogicalURL = currentLogical.appendingPathComponent(component)

            var info = stat()
            if lstat(nextRealPath, &info) == 0 {
                if (info.st_mode & S_IFMT) == S_IFLNK {
                    guard let resolved = ScriptFileAPI.realPath(nextRealPath) else {
                        throw ScriptFileAPI.failure("\(prefixPath) is a link that leads nowhere.")
                    }
                    guard ScriptFileAPI.isInside(resolved, realRoot) else {
                        throw ScriptFileAPI.failure(Self.scope.outsideMessage)
                    }
                    let targetURL = URL(fileURLWithPath: resolved)
                    var targetInfo = stat()
                    if lstat(resolved, &targetInfo) == 0 {
                        let targetMode = targetInfo.st_mode & S_IFMT
                        if targetMode == S_IFREG || targetMode == S_IFDIR {
                            let targetStatus = try ensureDownloaded(
                                logicalURL: nextLogicalURL,
                                probeURL: targetURL,
                                displayPath: prefixPath,
                                timeRemaining: timeRemaining,
                                shouldStop: shouldStop,
                            )
                            guard targetStatus == .downloaded else { return .missingItem(location) }
                        }
                    }
                    currentReal = resolved
                    currentLogical = nextLogicalURL
                    continue
                }

                let mode = info.st_mode & S_IFMT
                if mode == S_IFREG || mode == S_IFDIR {
                    let itemStatus = try ensureDownloaded(
                        logicalURL: nextLogicalURL,
                        probeURL: nextRealURL,
                        displayPath: prefixPath,
                        timeRemaining: timeRemaining,
                        shouldStop: shouldStop,
                    )
                    guard itemStatus == .downloaded else { return .missingItem(location) }
                }
                guard let resolved = ScriptFileAPI.realPath(nextRealPath) else { return .missingItem(location) }
                guard ScriptFileAPI.isInside(resolved, realRoot) else {
                    throw ScriptFileAPI.failure(Self.scope.outsideMessage)
                }
                currentReal = resolved
                currentLogical = nextLogicalURL
            } else {
                let itemStatus = try ensureDownloaded(
                    logicalURL: nextLogicalURL,
                    probeURL: nextRealURL,
                    displayPath: prefixPath,
                    timeRemaining: timeRemaining,
                    shouldStop: shouldStop,
                )
                guard itemStatus == .downloaded else { return .missingItem(location) }
                var materializedInfo = stat()
                guard lstat(nextRealPath, &materializedInfo) == 0 else { return .missingItem(location) }
                guard let resolved = ScriptFileAPI.realPath(nextRealPath) else {
                    if (materializedInfo.st_mode & S_IFMT) == S_IFLNK {
                        throw ScriptFileAPI.failure("\(prefixPath) is a link that leads nowhere.")
                    }
                    return .missingItem(location)
                }
                guard ScriptFileAPI.isInside(resolved, realRoot) else {
                    throw ScriptFileAPI.failure(Self.scope.outsideMessage)
                }
                currentReal = resolved
                currentLogical = nextLogicalURL
            }
        }

        return .ready(
            ScriptFileAPI.Location(path: location.path, components: location.components, url: URL(fileURLWithPath: currentReal)),
            realRoot: realRoot,
        )
    }

    // MARK: iCloud Bounded Download & Coordinated Reads

    private func triggerDownload(logicalURL: URL, probeURL: URL) {
        if let requestDownload {
            requestDownload(logicalURL)
            return
        }
        if let area = DataAreaRegistry.area(containing: logicalURL) {
            try? area.startDownloading(logicalURL)
        } else if let area = DataAreaRegistry.area(containing: probeURL) {
            try? area.startDownloading(probeURL)
        } else {
            try? FileManager.default.startDownloadingUbiquitousItem(at: logicalURL)
        }
    }

    private func ensureDownloaded(
        logicalURL: URL,
        probeURL: URL,
        displayPath: String,
        timeRemaining: () -> TimeInterval,
        shouldStop: () -> Bool,
    ) throws -> DataAreaItemStatus {
        let initial = DataAreaItems.withoutMaterializing { DataAreaItems.status(of: probeURL) }
        guard initial == .notDownloaded else { return initial }
        if shouldStop() { throw ScriptConversationAPI.stoppedError }

        triggerDownload(logicalURL: logicalURL, probeURL: probeURL)

        let budget = max(0, min(downloadTimeout, timeRemaining()))
        let deadline = Date().addingTimeInterval(budget)
        let interval = max(0.005, pollInterval)

        while true {
            if shouldStop() { throw ScriptConversationAPI.stoppedError }
            let status = DataAreaItems.withoutMaterializing { DataAreaItems.status(of: probeURL) }
            if status != .notDownloaded { return status }
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 {
                throw ScriptFileAPI.failure(Self.downloadingMessage(for: displayPath))
            }
            let sleepSeconds = min(interval, remaining)
            usleep(useconds_t(max(1, Int((sleepSeconds * 1_000_000).rounded()))))
        }
    }

    private func listDirectoryEntries(
        at dirURL: URL,
        logicalURL: URL,
        displayPath: String,
        timeRemaining: () -> TimeInterval,
        shouldStop: () -> Bool,
    ) throws -> [DataAreaItem] {
        do {
            return try DataAreaItems.withoutMaterializing { try DataAreaItems.contents(of: dirURL) }
        } catch let error as POSIXError where error.code == .EDEADLK {
            if shouldStop() { throw ScriptConversationAPI.stoppedError }
            triggerDownload(logicalURL: logicalURL, probeURL: dirURL)
            let budget = max(0, min(downloadTimeout, timeRemaining()))
            let deadline = Date().addingTimeInterval(budget)
            let interval = max(0.005, pollInterval)
            while true {
                if shouldStop() { throw ScriptConversationAPI.stoppedError }
                do {
                    return try DataAreaItems.withoutMaterializing { try DataAreaItems.contents(of: dirURL) }
                } catch let retryError as POSIXError where retryError.code == .EDEADLK {
                    let remaining = deadline.timeIntervalSinceNow
                    if remaining <= 0 {
                        throw ScriptFileAPI.failure(Self.downloadingMessage(for: displayPath))
                    }
                    let sleepSeconds = min(interval, remaining)
                    usleep(useconds_t(max(1, Int((sleepSeconds * 1_000_000).rounded()))))
                } catch {
                    throw ScriptFileAPI.failure("Could not list \(displayPath.isEmpty ? "the conversation folder" : displayPath).")
                }
            }
        } catch {
            throw ScriptFileAPI.failure("Could not list \(displayPath.isEmpty ? "the conversation folder" : displayPath).")
        }
    }

    private func readingCoordinated<T>(_ location: ScriptFileAPI.Location, _ body: (URL) throws -> T) throws -> T {
        do {
            return try DataAreaFiles.reading(location.url) { actual in
                try body(actual)
            }
        } catch let error as NSError where error.domain == ScriptFileAPI.errorDomain || error.domain == ScriptConversationAPI.stoppedError.domain {
            throw error
        } catch {
            throw ScriptFileAPI.failure("Could not read \(location.path).")
        }
    }
}
