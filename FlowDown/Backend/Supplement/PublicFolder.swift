import Foundation
import Storage
import UIKit

/// The public FlowDown folder in iCloud Drive: the `Documents` folder of the sync container, made visible by
/// `NSUbiquitousContainers` (`NSUbiquitousContainerIsDocumentScopePublic`) in the Info plists.
///
/// It only ever holds two folders, `Exports` and `Generated Images`, named in the language of the app when they are
/// made; later launches reuse a folder there under any language's name (`Kind.knownNames`), so none is made twice.
/// The app only writes into them, one way, and never reads anything back: deleting or editing what is there changes
/// nothing in the app. The data area lives beside `Documents`, at
/// `<container>/FlowDown/` (`DataAreaLayout.iCloudFolderName`), and is never exposed. Without iCloud (signed out, or
/// iCloud Drive off for the app), or with the app's iCloud sync setting off, nothing happens and nothing is written
/// anywhere else.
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
        let known = (knownNames ?? kind.knownNames()).union([preferred])
        let existing = (try? fileManager.contentsOfDirectory(at: documents, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        let matching = existing.filter { url in
            guard (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { return false }
            return known.contains { $0.compare(url.lastPathComponent, options: [.caseInsensitive]) == .orderedSame }
        }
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

    // MARK: The app

    /// File work for the public folder, in order, off the main thread.
    private static let queue = DispatchQueue(label: "wiki.qaq.flowdown.public-folder", qos: .utility)

    /// Whether anything goes into the public folder: iCloud is signed in and the user's iCloud sync setting
    /// (`SyncSettings.isSyncEnabled`) is on. A user who keeps data on this device only gets nothing put into iCloud Drive.
    static func isEnabled(iCloudSignedIn: Bool, syncEnabled: Bool) -> Bool {
        iCloudSignedIn && syncEnabled
    }

    /// `isEnabled` now (cheap; the container itself is looked up on `queue`).
    static var isEnabled: Bool {
        isEnabled(iCloudSignedIn: FileManager.default.ubiquityIdentityToken != nil, syncEnabled: SyncSettings.isSyncEnabled)
    }

    /// `<container>/Documents` (on `queue` only: the lookup can take a while), nil without iCloud for the app.
    private static func documentsURL() -> URL? {
        guard isEnabled,
              let container = FileManager.default.url(forUbiquityContainerIdentifier: CloudKitConfig.containerIdentifier)
        else { return nil }
        return documentsURL(in: container)
    }

    /// At launch: both folders made, so the public folder shows them.
    static func prepare() {
        guard isEnabled else { return }
        queue.async {
            guard let documents = documentsURL() else { return }
            for kind in Kind.allCases {
                do { _ = try folder(kind, in: documents) } catch {
                    Logger.app.errorFile("[PublicFolder] cannot make a folder in iCloud Drive: \(error)")
                }
            }
        }
    }

    /// A copy of what an export hands to the share sheet, kept in `Exports`. The items are linked (or copied) into a
    /// staging folder first, at once, so the share sheet can move or delete its own files whenever it likes.
    static func saveExportCopies(of items: [URL]) {
        guard isEnabled, !items.isEmpty else { return }
        let staging = disposableResourcesDir
            .appendingPathComponent("PublicExports", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let fileManager = FileManager.default
        var staged: [URL] = []
        do {
            try fileManager.createDirectory(at: staging, withIntermediateDirectories: true)
            for item in items {
                let target = staging.appendingPathComponent(item.lastPathComponent)
                do { try fileManager.linkItem(at: item, to: target) } catch { try fileManager.copyItem(at: item, to: target) }
                staged.append(target)
            }
        } catch {
            Logger.app.errorFile("[PublicFolder] cannot stage an export: \(error)")
        }
        queue.async {
            defer { try? fileManager.removeItem(at: staging) }
            guard !staged.isEmpty, let documents = documentsURL() else { return }
            do {
                let exports = try folder(.exports, in: documents)
                for item in staged {
                    try copy(item, named: item.lastPathComponent, into: exports)
                }
            } catch {
                Logger.app.errorFile("[PublicFolder] cannot keep a copy of an export in iCloud Drive: \(error)")
            }
        }
    }

    /// A copy of an image a model generated, kept in `Generated Images` under its date and time.
    static func saveGeneratedImage(_ data: Data, date: Date = Date()) {
        guard isEnabled, !data.isEmpty else { return }
        queue.async {
            guard let documents = documentsURL() else { return }
            var bytes = data
            var ext = imagePathExtension(of: data)
            if ext == nil, let png = UIImage(data: data)?.pngData() {
                bytes = png
                ext = "png"
            }
            guard let ext else { return }
            do {
                let images = try folder(.generatedImages, in: documents)
                try write(bytes, named: imageFileName(date: date, pathExtension: ext), into: images)
            } catch {
                Logger.app.errorFile("[PublicFolder] cannot keep a copy of a generated image in iCloud Drive: \(error)")
            }
        }
    }
}
