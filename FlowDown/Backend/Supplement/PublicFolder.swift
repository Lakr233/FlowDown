import Foundation
import Storage
import UIKit

/// Where exports and model-generated images are kept for the user, in two folders, `Exports` and `Generated Images`,
/// in one place only:
///
/// - **iPhone and iPad: the FlowDown location of the Files app** (`SharedFiles`, served by the `FlowDownFileProvider`
///   extension), whatever the iCloud and sync state. Nothing is written into iCloud Drive; what earlier versions put
///   there stays.
/// - **Mac: iCloud Drive.** A Mac has no FlowDown location. The `Documents` folder of the sync container is made visible by
///   `NSUbiquitousContainers` (`NSUbiquitousContainerIsDocumentScopePublic`) in the Info plists. Only with iCloud signed
///   in and the app's iCloud sync setting on; without them nothing is written. An iPhone sees this folder too.
///
/// The folders are named in the language of the app when they are made; later launches reuse a folder under any
/// language's name (`Kind.knownNames`), so none is made twice. When the app's language changed, the folders in Files are
/// renamed to it at launch (`renameToAppLanguage`); those in iCloud Drive keep their names, as several devices share
/// them. Nothing else in either place is touched. The app only writes into them, one way, and never reads anything back:
/// deleting or editing what is there changes nothing in the app. The data area lives beside `Documents`, at
/// `<container>/FlowDown/` (`DataAreaLayout.iCloudFolderName`), and is never exposed.
enum PublicFolder {
    enum Kind: CaseIterable {
        case exports
        case generatedImages

        /// The key of the folder's name in `Localizable.xcstrings`.
        var key: String {
            switch self {
            case .exports: "Exports"
            case .generatedImages: "Generated Images"
            }
        }

        /// The name a new folder gets: in the language the app runs in.
        var localizedName: String {
            switch self {
            case .exports: String(localized: "Exports")
            case .generatedImages: String(localized: "Generated Images")
            }
        }

        /// The folder's name in every language the app ships (and the English key), so a folder made in another
        /// language is found again instead of a second one being made.
        func knownNames(in bundle: Bundle = .main) -> Set<String> {
            var names: Set<String> = [key]
            for localization in bundle.localizations {
                guard let path = bundle.path(forResource: localization, ofType: "lproj"), let lproj = Bundle(path: path) else { continue }
                let name = lproj.localizedString(forKey: key, value: key, table: "Localizable")
                if !name.isEmpty { names.insert(name) }
            }
            return names
        }
    }

    /// `<container>/Documents`: the public folder and nothing else.
    static func documentsURL(in container: URL) -> URL {
        container.appendingPathComponent("Documents", isDirectory: true)
    }

    // MARK: Names

    /// `2026-12-22 02-44-10.png`: a generated image's name, its date and time in the current time zone.
    static func imageFileName(date: Date, pathExtension: String, timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd HH-mm-ss"
        return "\(formatter.string(from: date)).\(pathExtension)"
    }

    /// `name` in `folder`, or `name 2`, `name 3`, ... (before the extension) when something is already there.
    static func uniqueURL(for name: String, in folder: URL, exists: (URL) -> Bool) -> URL {
        let first = folder.appendingPathComponent(name)
        guard exists(first) else { return first }
        let ext = (name as NSString).pathExtension
        let base = ext.isEmpty ? name : (name as NSString).deletingPathExtension
        var index = 2
        while true {
            let candidate = ext.isEmpty ? "\(base) \(index)" : "\(base) \(index).\(ext)"
            let url = folder.appendingPathComponent(candidate)
            if !exists(url) { return url }
            index += 1
        }
    }

    /// The extension of an image's bytes (`png`, `jpg`, `gif`, `webp`, `heic`), nil when not one of them.
    static func imagePathExtension(of data: Data) -> String? {
        let bytes = [UInt8](data.prefix(16))
        if bytes.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "png" }
        if bytes.starts(with: [0xFF, 0xD8, 0xFF]) { return "jpg" }
        if bytes.starts(with: Array("GIF8".utf8)) { return "gif" }
        if bytes.count >= 12, bytes.starts(with: Array("RIFF".utf8)), Array(bytes[8 ..< 12]) == Array("WEBP".utf8) { return "webp" }
        if bytes.count >= 12, Array(bytes[4 ..< 8]) == Array("ftyp".utf8) {
            let brand = String(decoding: bytes[8 ..< 12], as: UTF8.self)
            if ["heic", "heix", "mif1", "msf1", "hevc"].contains(brand) { return "heic" }
        }
        return nil
    }

    // MARK: Folders

    /// The folder of `kind` in `documents`: one already there under any of `knownNames` (any language's name), or a
    /// new one named `preferredName`. Created inside a coordinated write.
    static func folder(
        _ kind: Kind, in documents: URL, preferredName: String? = nil, knownNames: Set<String>? = nil,
        fileManager: FileManager = .default,
    ) throws -> URL {
        let preferred = preferredName ?? kind.localizedName
        let existing = (try? fileManager.contentsOfDirectory(at: documents, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        let matching = folders(named: (knownNames ?? kind.knownNames()).union([preferred]), among: existing)
        if let found = matching.first(where: { $0.lastPathComponent == preferred })
            ?? matching.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }).first
        {
            return found
        }
        let url = documents.appendingPathComponent(preferred, isDirectory: true)
        try coordinatedWrite(at: url) { target in
            try fileManager.createDirectory(at: target, withIntermediateDirectories: true)
        }
        return url
    }

    private static func folders(named names: Set<String>, among urls: [URL]) -> [URL] {
        urls.filter { url in
            guard (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { return false }
            return names.contains { isSameName($0, url.lastPathComponent) }
        }
    }

    private static func isSameName(_ lhs: String, _ rhs: String) -> Bool {
        lhs.compare(rhs, options: [.caseInsensitive]) == .orderedSame
    }

    /// Renames the folder of `kind` in the local folder to its name in the app's language, with everything in it, when it
    /// is there under another language's name. Only when it is the only folder of its kind and nothing has the new name;
    /// otherwise everything stays as it is. Nothing is merged or deleted. Returns the folder's new place when it was
    /// renamed.
    @discardableResult
    static func renameToAppLanguage(
        _ kind: Kind, in local: URL, preferredName: String? = nil, knownNames: Set<String>? = nil,
        fileManager: FileManager = .default,
    ) throws -> URL? {
        let preferred = preferredName ?? kind.localizedName
        let existing = try fileManager.contentsOfDirectory(at: local, includingPropertiesForKeys: [.isDirectoryKey])
        let matching = folders(named: knownNames ?? kind.knownNames(), among: existing)
        guard matching.count == 1, let source = matching.first,
              !existing.contains(where: { isSameName($0.lastPathComponent, preferred) })
        else { return nil }
        let destination = local.appendingPathComponent(preferred, isDirectory: true)
        let coordinator = NSFileCoordinator(filePresenter: nil)
        var coordinationError: NSError?
        var moveError: Error?
        coordinator.coordinate(writingItemAt: source, options: .forMoving, writingItemAt: destination, options: [], error: &coordinationError) { from, to in
            do {
                coordinator.item(at: from, willMoveTo: to)
                // Fails, and changes nothing, when something got the name in the meantime.
                try fileManager.moveItem(at: from, to: to)
                coordinator.item(at: from, didMoveTo: to)
            } catch { moveError = error }
        }
        if let error = coordinationError ?? moveError { throw error }
        return destination
    }

    /// Writes `body` at `url` inside an `NSFileCoordinator` write.
    static func coordinatedWrite(at url: URL, _ body: (URL) throws -> Void) throws {
        var coordinationError: NSError?
        var bodyError: Error?
        NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: url, options: [], error: &coordinationError) { target in
            do { try body(target) } catch { bodyError = error }
        }
        if let error = coordinationError ?? bodyError { throw error }
    }

    /// Copies `source` into `folder` under `name` (made unique), inside a coordinated write.
    @discardableResult
    static func copy(_ source: URL, named name: String, into folder: URL, fileManager: FileManager = .default) throws -> URL {
        let destination = uniqueURL(for: name, in: folder) { fileManager.fileExists(atPath: $0.path) }
        try coordinatedWrite(at: destination) { try fileManager.copyItem(at: source, to: $0) }
        return destination
    }

    /// Writes `data` into `folder` under `name` (made unique), inside a coordinated write.
    @discardableResult
    static func write(_ data: Data, named name: String, into folder: URL, fileManager: FileManager = .default) throws -> URL {
        let destination = uniqueURL(for: name, in: folder) { fileManager.fileExists(atPath: $0.path) }
        try coordinatedWrite(at: destination) { try data.write(to: $0, options: .withoutOverwriting) }
        return destination
    }

    // MARK: Saving

    /// Credential-bearing configuration exports (`.fdmodel`, `.fdmcp`) carry plaintext credentials by design and must
    /// NEVER be duplicated into the public `Exports` folder.
    static func shouldExcludeFromPublicExports(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        if ext == SmallFileKind.model.fileExtension || ext == SmallFileKind.mcp.fileExtension {
            return true
        }
        return false
    }

    /// Copies each eligible item in `items` into the Exports folder in `root`.
    /// Excludes credential-bearing `.fdmodel` and `.fdmcp` exports. Returns what was written.
    @discardableResult
    static func saveExport(_ items: [URL], into root: URL, fileManager: FileManager = .default) -> [URL] {
        let allowedItems = items.filter { !shouldExcludeFromPublicExports($0) }
        guard !allowedItems.isEmpty else { return [] }
        do {
            let exports = try folder(.exports, in: root, fileManager: fileManager)
            return allowedItems.compactMap { item in
                do { return try copy(item, named: item.lastPathComponent, into: exports, fileManager: fileManager) } catch {
                    Logger.app.errorFile("[PublicFolder] cannot keep a copy of an export: \(error.logCode)")
                    return nil
                }
            }
        } catch {
            Logger.app.errorFile("[PublicFolder] cannot make the exports folder: \(error.logCode)")
            return []
        }
    }

    /// Writes a generated image into the Generated Images folder in `root`, named after its date and time. Bytes that are
    /// not a known image format are converted to PNG; nothing is written when they are not an image at all. Returns what
    /// was written.
    @discardableResult
    static func saveGeneratedImage(_ data: Data, date: Date, into root: URL, fileManager: FileManager = .default) -> URL? {
        guard !data.isEmpty else { return nil }
        var bytes = data
        var ext = imagePathExtension(of: data)
        if ext == nil, let png = UIImage(data: data)?.pngData() {
            bytes = png
            ext = "png"
        }
        guard let ext else { return nil }
        do {
            let images = try folder(.generatedImages, in: root, fileManager: fileManager)
            return try write(bytes, named: imageFileName(date: date, pathExtension: ext), into: images, fileManager: fileManager)
        } catch {
            Logger.app.errorFile("[PublicFolder] cannot keep a copy of a generated image: \(error.logCode)")
            return nil
        }
    }

    /// The one place files go: the FlowDown location of the Files app on a device that has it (nil when it cannot be
    /// reached, never iCloud Drive instead), else `<container>/Documents` in iCloud Drive, only when `isEnabled`.
    static func root(hasLocalFolder: Bool, local: URL?, iCloudContainer: () -> URL?, iCloudSignedIn: Bool, syncEnabled: Bool) -> URL? {
        if hasLocalFolder { return local }
        guard isEnabled(iCloudSignedIn: iCloudSignedIn, syncEnabled: syncEnabled) else { return nil }
        return iCloudContainer().map(documentsURL(in:))
    }

    // MARK: The app

    /// File work, in order, off the main thread.
    private static let queue = DispatchQueue(label: "wiki.qaq.flowdown.public-folder", qos: .utility)

    /// Whether a Mac puts anything into iCloud Drive: iCloud is signed in and the user's iCloud sync setting
    /// (`SyncSettings.isSyncEnabled`) is on. A user who keeps data on this device only gets nothing put into iCloud Drive.
    static func isEnabled(iCloudSignedIn: Bool, syncEnabled: Bool) -> Bool {
        iCloudSignedIn && syncEnabled
    }

    /// `isEnabled` now (cheap; the container itself is looked up on `queue`).
    static var isEnabled: Bool {
        isEnabled(iCloudSignedIn: FileManager.default.ubiquityIdentityToken != nil, syncEnabled: SyncSettings.isSyncEnabled)
    }

    /// Whether this device has the local folder: iPhone and iPad do, a Mac does not (it only has iCloud Drive).
    static var hasLocalFolder: Bool {
        #if targetEnvironment(macCatalyst)
            return false
        #else
            return true
        #endif
    }

    /// Whether anything is saved at all right now.
    static var savesAnything: Bool { hasLocalFolder || isEnabled }

    /// The local folder: on iPhone and iPad the FlowDown location of the Files app (`SharedFiles`, served by the
    /// `FlowDownFileProvider` extension from the App Group container), created when missing. Nil on a Mac, and when
    /// the App Group container is unavailable.
    static func localRootURL() -> URL? {
        #if targetEnvironment(macCatalyst)
            return nil
        #else
            return SharedFilesDomain.folderURL
        #endif
    }

    /// Where files go now (on `queue` only: the iCloud container lookup can take a while).
    private static func currentRoot() -> URL? {
        root(
            hasLocalFolder: hasLocalFolder,
            local: localRootURL(),
            iCloudContainer: { FileManager.default.url(forUbiquityContainerIdentifier: CloudKitConfig.containerIdentifier) },
            iCloudSignedIn: FileManager.default.ubiquityIdentityToken != nil,
            syncEnabled: SyncSettings.isSyncEnabled,
        )
    }

    /// Tells the Files app to look again at `root` and the given folders inside it.
    private static func signalFiles(root: URL, folders: [URL]) {
        #if !targetEnvironment(macCatalyst)
            let base = root.standardizedFileURL.resolvingSymlinksInPath().path
            let inside = folders
                .filter { $0.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath().path == base }
                .map(\.lastPathComponent)
            SharedFilesDomain.signalChanges(inFolders: [""] + inside)
        #endif
    }

    /// At launch: both folders made, so the Files app (iCloud Drive on a Mac) shows them, and named in the app's language
    /// in the Files app.
    static func prepare() {
        guard savesAnything else { return }
        queue.async {
            guard let root = currentRoot() else { return }
            signalFiles(root: root, folders: prepareFolders(in: root, renaming: hasLocalFolder))
        }
    }

    /// Both folders in `root`, made when missing, and renamed to the app's language when `renaming`.
    static func prepareFolders(in root: URL, renaming: Bool) -> [URL] {
        Kind.allCases.compactMap { kind in
            if renaming {
                do { try renameToAppLanguage(kind, in: root) } catch {
                    Logger.app.errorFile("[PublicFolder] cannot rename a folder to the app's language: \(error.logCode)")
                }
            }
            do { return try folder(kind, in: root) } catch {
                Logger.app.errorFile("[PublicFolder] cannot make a folder: \(error.logCode)")
                return nil
            }
        }
    }

    /// A copy of what an export hands to the share sheet, kept in Exports. The items are linked (or copied) into a staging
    /// folder first, at once, so the share sheet can move or delete its own files whenever it likes.
    /// Excludes credential-bearing `.fdmodel` and `.fdmcp` exports so plaintext API keys never land in public folders.
    static func saveExportCopies(of items: [URL]) {
        let allowedItems = items.filter { !shouldExcludeFromPublicExports($0) }
        guard savesAnything, !allowedItems.isEmpty else { return }
        let staging = disposableResourcesDir
            .appendingPathComponent("PublicExports", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let fileManager = FileManager.default
        var staged: [URL] = []
        do {
            try fileManager.createDirectory(at: staging, withIntermediateDirectories: true)
            for item in allowedItems {
                let target = staging.appendingPathComponent(item.lastPathComponent)
                do { try fileManager.linkItem(at: item, to: target) } catch { try fileManager.copyItem(at: item, to: target) }
                staged.append(target)
            }
        } catch {
            Logger.app.errorFile("[PublicFolder] cannot stage an export: \(error.logCode)")
        }
        queue.async {
            defer { try? fileManager.removeItem(at: staging) }
            guard !staged.isEmpty else { return }
            guard let root = currentRoot() else {
                return Logger.app.errorFile("[PublicFolder] an export is not kept: its folder cannot be reached")
            }
            let written = saveExport(staged, into: root)
            signalFiles(root: root, folders: written.map { $0.deletingLastPathComponent() })
        }
    }

    /// A copy of an image a model generated, kept in Generated Images under its date and time.
    static func saveGeneratedImage(_ data: Data, date: Date = Date()) {
        guard savesAnything, !data.isEmpty else { return }
        queue.async {
            guard let root = currentRoot() else {
                return Logger.app.errorFile("[PublicFolder] a generated image is not kept: its folder cannot be reached")
            }
            guard let written = saveGeneratedImage(data, date: date, into: root) else { return }
            signalFiles(root: root, folders: [written.deletingLastPathComponent()])
        }
    }

    #if DEBUG
        /// `FLOWDOWN_DEBUG_GENERATED_IMAGE=1` (Debug builds only): saves one sample image through `saveGeneratedImage`
        /// at launch, as if a model had made it, so the Generated Images folder can be checked without a live model.
        static let debugGeneratedImageEnvironmentKey = "FLOWDOWN_DEBUG_GENERATED_IMAGE"

        static func saveDebugGeneratedImageIfRequested() {
            guard ProcessInfo.processInfo.environment[debugGeneratedImageEnvironmentKey] == "1" else { return }
            let size = CGSize(width: 512, height: 512)
            let image = UIGraphicsImageRenderer(size: size).image { context in
                let colors = [UIColor.systemIndigo.cgColor, UIColor.systemTeal.cgColor] as CFArray
                if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1]) {
                    context.cgContext.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: size.width, y: size.height), options: [])
                }
                let text = NSAttributedString(string: "FlowDown", attributes: [
                    .font: UIFont.systemFont(ofSize: 64, weight: .bold), .foregroundColor: UIColor.white,
                ])
                let bounds = text.size()
                text.draw(at: CGPoint(x: (size.width - bounds.width) / 2, y: (size.height - bounds.height) / 2))
            }
            if let png = image.pngData() { saveGeneratedImage(png) }
        }
    #endif
}
