import Foundation
import Storage
import UIKit

/// Where exports and model-generated images are kept for the user, in two folders, `Exports` and `Generated Images`:
///
/// - **iPhone and iPad: the local folder, always.** The FlowDown location of the Files app (`SharedFiles`, served by
///   the `FlowDownFileProvider` extension), whatever the iCloud and sync state. This is where people look first.
/// - **iCloud Drive, too, when it is on.** The `Documents` folder of the sync container, made visible by
///   `NSUbiquitousContainers` (`NSUbiquitousContainerIsDocumentScopePublic`) in the Info plists, so a Mac sees the
///   same files. Only with iCloud signed in and the app's iCloud sync setting on.
/// - **Mac: iCloud Drive only.** A Mac has no local Files location; without iCloud nothing is written.
///
/// Both copies are written at the same moment under the same name. They are separate files: deleting or editing one
/// does not touch the other. The folders are named in the language of the app when they are made; later launches
/// reuse a folder under any language's name (`Kind.knownNames`), so none is made twice. When the app's language changed,
/// the local folders are renamed to it at launch (`renameToAppLanguage`); those in iCloud Drive keep their names, as
/// several devices share them. Nothing else in either place is touched. The app only writes into them, one way, and
/// never reads anything back: deleting or editing what is there changes nothing in the app. The data area lives beside
/// `Documents`, at `<container>/FlowDown/` (`DataAreaLayout.iCloudFolderName`), and is never exposed.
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

    // MARK: Saving into every place at once

    /// A name for `name` that is free in every one of `folders`, so a file gets the same name in each place: `name`,
    /// or `name 2`, `name 3`, ... (before the extension) when any folder already has something under it.
    static func uniqueName(for name: String, in folders: [URL], exists: (URL) -> Bool) -> String {
        func taken(_ candidate: String) -> Bool { folders.contains { exists($0.appendingPathComponent(candidate)) } }
        guard taken(name) else { return name }
        let ext = (name as NSString).pathExtension
        let base = ext.isEmpty ? name : (name as NSString).deletingPathExtension
        var index = 2
        while true {
            let candidate = ext.isEmpty ? "\(base) \(index)" : "\(base) \(index).\(ext)"
            if !taken(candidate) { return candidate }
            index += 1
        }
    }

    /// The folder of `kind` in each of `roots` that could be made, in order. A root that fails is left out (and
    /// logged), so one place failing never stops the others.
    static func folders(_ kind: Kind, in roots: [URL], fileManager: FileManager = .default) -> [URL] {
        roots.compactMap { root in
            do { return try folder(kind, in: root, fileManager: fileManager) } catch {
                Logger.app.errorFile("[PublicFolder] cannot make a folder in \(root.lastPathComponent): \(error)")
                return nil
            }
        }
    }

    /// Credential-bearing configuration exports (`.fdmodel`, `.fdmcp`) carry plaintext credentials by design and must
    /// NEVER be duplicated into public `Exports` folders (local Files or iCloud Drive).
    static func shouldExcludeFromPublicExports(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        if ext == SmallFileKind.model.fileExtension || ext == SmallFileKind.mcp.fileExtension {
            return true
        }
        return false
    }

    /// Copies each eligible item in `items` into the Exports folder of every one of `roots`, under the same name in each.
    /// Excludes credential-bearing `.fdmodel` and `.fdmcp` exports. Returns what was written.
    @discardableResult
    static func saveExport(_ items: [URL], into roots: [URL], fileManager: FileManager = .default) -> [URL] {
        let allowedItems = items.filter { !shouldExcludeFromPublicExports($0) }
        guard !allowedItems.isEmpty else { return [] }
        let exports = folders(.exports, in: roots, fileManager: fileManager)
        guard !exports.isEmpty else { return [] }
        var written: [URL] = []
        for item in allowedItems {
            let name = uniqueName(for: item.lastPathComponent, in: exports) { fileManager.fileExists(atPath: $0.path) }
            for folder in exports {
                do { try written.append(copy(item, named: name, into: folder, fileManager: fileManager)) } catch {
                    Logger.app.errorFile("[PublicFolder] cannot keep a copy of an export in \(folder.path): \(error)")
                }
            }
        }
        return written
    }

    /// Writes a generated image into the Generated Images folder of every one of `roots`, under the same name (its
    /// date and time) in each. Bytes that are not a known image format are converted to PNG; nothing is written when
    /// they are not an image at all. Returns what was written.
    @discardableResult
    static func saveGeneratedImage(_ data: Data, date: Date, into roots: [URL], fileManager: FileManager = .default) -> [URL] {
        guard !data.isEmpty, !roots.isEmpty else { return [] }
        var bytes = data
        var ext = imagePathExtension(of: data)
        if ext == nil, let png = UIImage(data: data)?.pngData() {
            bytes = png
            ext = "png"
        }
        guard let ext else { return [] }
        let images = folders(.generatedImages, in: roots, fileManager: fileManager)
        let name = uniqueName(for: imageFileName(date: date, pathExtension: ext), in: images) { fileManager.fileExists(atPath: $0.path) }
        var written: [URL] = []
        for folder in images {
            do { try written.append(write(bytes, named: name, into: folder, fileManager: fileManager)) } catch {
                Logger.app.errorFile("[PublicFolder] cannot keep a copy of a generated image in \(folder.path): \(error)")
            }
        }
        return written
    }

    /// The places files go, in order: the local folder when the device has one (iPhone and iPad; nil on a Mac), then
    /// `<container>/Documents` in iCloud Drive, only when iCloud is signed in and sync is on (`isEnabled`).
    static func roots(local: URL?, iCloudContainer: URL?, iCloudSignedIn: Bool, syncEnabled: Bool) -> [URL] {
        var roots: [URL] = []
        if let local { roots.append(local) }
        if isEnabled(iCloudSignedIn: iCloudSignedIn, syncEnabled: syncEnabled), let iCloudContainer {
            roots.append(documentsURL(in: iCloudContainer))
        }
        return roots
    }

    // MARK: The app

    /// File work for both places, in order, off the main thread.
    private static let queue = DispatchQueue(label: "wiki.qaq.flowdown.public-folder", qos: .utility)

    /// Whether anything goes into iCloud Drive: iCloud is signed in and the user's iCloud sync setting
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

    /// Both places now (on `queue` only: the iCloud container lookup can take a while).
    private static func currentRoots() -> (local: URL?, all: [URL]) {
        let local = localRootURL()
        let signedIn = FileManager.default.ubiquityIdentityToken != nil
        let syncEnabled = SyncSettings.isSyncEnabled
        let container = isEnabled(iCloudSignedIn: signedIn, syncEnabled: syncEnabled)
            ? FileManager.default.url(forUbiquityContainerIdentifier: CloudKitConfig.containerIdentifier)
            : nil
        return (local, roots(local: local, iCloudContainer: container, iCloudSignedIn: signedIn, syncEnabled: syncEnabled))
    }

    /// Tells the Files app to look again at the local folder and the given folders inside it.
    private static func signalFiles(local: URL?, folders: [URL]) {
        #if !targetEnvironment(macCatalyst)
            guard let local else { return }
            let base = local.standardizedFileURL.resolvingSymlinksInPath().path
            let inside = folders
                .filter { $0.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath().path == base }
                .map(\.lastPathComponent)
            SharedFilesDomain.signalChanges(inFolders: [""] + inside)
        #endif
    }

    /// At launch: both folders made in every place, so the Files app (and iCloud Drive, when on) shows them, and the local
    /// ones named in the app's language.
    static func prepare() {
        guard savesAnything else { return }
        queue.async {
            let (local, all) = currentRoots()
            signalFiles(local: local, folders: prepareFolders(local: local, in: all))
        }
    }

    /// Both folders in each of `roots`, made when missing; only those in `local` are renamed to the app's language.
    static func prepareFolders(local: URL?, in roots: [URL]) -> [URL] {
        Kind.allCases.flatMap { kind in
            if let local {
                do { try renameToAppLanguage(kind, in: local) } catch {
                    Logger.app.errorFile("[PublicFolder] cannot rename a folder to the app's language: \(error)")
                }
            }
            return folders(kind, in: roots)
        }
    }

    /// A copy of what an export hands to the share sheet, kept in Exports: always in the local folder (iPhone and
    /// iPad), and in iCloud Drive too when it is on. The items are linked (or copied) into a staging folder first, at
    /// once, so the share sheet can move or delete its own files whenever it likes.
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
            Logger.app.errorFile("[PublicFolder] cannot stage an export: \(error)")
        }
        queue.async {
            defer { try? fileManager.removeItem(at: staging) }
            guard !staged.isEmpty else { return }
            let (local, all) = currentRoots()
            let written = saveExport(staged, into: all)
            signalFiles(local: local, folders: written.map { $0.deletingLastPathComponent() })
        }
    }

    /// A copy of an image a model generated, kept in Generated Images under its date and time: always in the local
    /// folder (iPhone and iPad), and in iCloud Drive too when it is on.
    static func saveGeneratedImage(_ data: Data, date: Date = Date()) {
        guard savesAnything, !data.isEmpty else { return }
        queue.async {
            let (local, all) = currentRoots()
            let written = saveGeneratedImage(data, date: date, into: all)
            signalFiles(local: local, folders: written.map { $0.deletingLastPathComponent() })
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
