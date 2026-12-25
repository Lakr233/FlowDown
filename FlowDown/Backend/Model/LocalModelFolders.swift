import CryptoKit
import Darwin
import Foundation
import os
import Storage

/// A folder in the local model directory that is not offered as a model. It is only reported, never changed.
struct LocalModelIssue: Hashable {
    enum Reason: Hashable {
        case missingManifest
        case unreadableManifest
        case missingContent
        /// `usedFolder` is the name of the folder that is offered for the same identifier.
        case duplicate(identifier: String, usedFolder: String)
    }

    let folderName: String
    let reason: Reason
}

extension LocalModelIssue.Reason: CustomStringConvertible {
    var description: String {
        switch self {
        case .missingManifest: "missing manifest"
        case .unreadableManifest: "unreadable manifest"
        case .missingContent: "missing content"
        case let .duplicate(identifier, usedFolder): "duplicate of \(identifier), using \(SyncLog.file(usedFolder))"
        }
    }
}

/// Finds the installed models and remembers which folder holds which identifier.
///
/// The identifier comes from the manifest, so a renamed folder is still the same model.
/// Nothing here writes to, moves or removes anything in the model directory, but for `adoptPackageNames`.
final class LocalModelFolders: Sendable {
    struct Snapshot: Equatable {
        var models: [LocalModel] = []
        /// Keyed by lowercased identifier, the way models are looked up.
        var folders: [String: URL] = [:]
        var issues: [LocalModelIssue] = []
    }

    let directory: URL
    /// Whether a model gets a folder called after it, `Qwen3-4B-4bit.fdlm`, rather than after its identifier.
    let namesPackages: Bool
    private let latest = OSAllocatedUnfairLock(uncheckedState: Snapshot())

    private let log: @Sendable (LogLevel, String) -> Void

    init(
        directory: URL,
        namesPackages: Bool = false,
        log: @escaping @Sendable (LogLevel, String) -> Void = { level, message in
            if level == .error { Logger.model.errorFile(message) } else { Logger.model.infoFile(message) }
        },
    ) {
        self.directory = directory
        self.namesPackages = namesPackages
        self.log = log
    }

    var issues: [LocalModelIssue] { latest.withLockUnchecked { $0.issues } }

    static func manifestURL(in folder: URL) -> URL { folder.appendingPathComponent("manifest").appendingPathComponent("info.plist") }
    static func contentURL(in folder: URL) -> URL { folder.appendingPathComponent("content") }

    /// Reads the directory again, logs issue transitions, and reports whether models, folder paths, or issues changed.
    @discardableResult
    func refreshWithDelta() -> (snapshot: Snapshot, changed: Bool) {
        let snapshot = read()
        let previous = latest.withLockUnchecked { state in
            defer { state = snapshot }
            return state
        }
        for issue in snapshot.issues where !previous.issues.contains(issue) {
            log(.error, "local model folder not usable, kept on disk: \(SyncLog.file(issue.folderName)): \(issue.reason)")
        }
        for issue in previous.issues where !snapshot.issues.contains(issue) {
            log(.info, "local model folder issue cleared: \(SyncLog.file(issue.folderName)): \(issue.reason)")
        }
        return (snapshot, previous != snapshot)
    }

    /// Reads the directory again and logs the issues that appeared or went away since the last read.
    @discardableResult
    func refresh() -> Snapshot {
        refreshWithDelta().snapshot
    }

    /// The folder recorded by the last scan without refreshing from disk.
    func cachedFolder(for identifier: String) -> URL? {
        latest.withLockUnchecked { $0.folders[identifier.lowercased()] }
    }

    /// The folder that holds the model right now, even if it was renamed after the last read.
    func folder(for identifier: String) -> URL? {
        let key = identifier.lowercased()
        if let known = latest.withLockUnchecked({ $0.folders[key] }), Self.readModel(in: known)?.id.lowercased() == key { return known }
        return refresh().folders[key]
    }

    static func readModel(in folder: URL) -> LocalModel? {
        let decoder = PropertyListDecoder()
        guard let data = try? Data(contentsOf: manifestURL(in: folder)),
              var model = try? decoder.decode(LocalModel.self, from: data),
              let identity = try? decoder.decode(Identity.self, from: data)
        else { return nil }
        // LocalModel makes up a random identifier when the manifest has none.
        if !identity.isStored { model.id = derivedIdentifier(for: model) }
        return model
    }

    private struct Identity: Decodable {
        var id: String?
        var isStored: Bool { !(id?.isEmpty ?? true) }
    }

    /// Whether the manifest names the identifier `readModel` gives.
    static func storesIdentifier(in folder: URL) -> Bool {
        guard let data = try? Data(contentsOf: manifestURL(in: folder)) else { return false }
        return (try? PropertyListDecoder().decode(Identity.self, from: data))?.isStored ?? false
    }

    /// Built from the fields that never change after installation, so scans, renames and edits keep it.
    private static func derivedIdentifier(for model: LocalModel) -> String {
        let seed = "\(model.model_identifier)|\(model.downloaded.timeIntervalSinceReferenceDate)"
        let b = Array(SHA256.hash(data: Data(seed.utf8)))
        return UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15])).uuidString
    }

    private func read() -> Snapshot {
        let fm = FileManager.default
        var snapshot = Snapshot()
        var candidates: [String: [(name: String, model: LocalModel)]] = [:]

        let items = (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles)) ?? []
        for item in items where Self.isDirectory(item) {
            let name = item.lastPathComponent
            let folder = directory.appendingPathComponent(name)
            if !fm.fileExists(atPath: Self.manifestURL(in: folder).path) {
                snapshot.issues.append(.init(folderName: name, reason: .missingManifest))
            } else if let model = Self.readModel(in: folder) {
                if Self.isDirectory(Self.contentURL(in: folder)) {
                    candidates[model.id.lowercased(), default: []].append((name, model))
                } else {
                    snapshot.issues.append(.init(folderName: name, reason: .missingContent))
                }
            } else {
                snapshot.issues.append(.init(folderName: name, reason: .unreadableManifest))
            }
        }

        for (key, group) in candidates {
            // The folder the app named itself wins, then the first name in order.
            let sorted = group.sorted { Self.preference($0.name, for: $0.model) < Self.preference($1.name, for: $1.model) }
            let used = sorted[0]
            snapshot.models.append(used.model)
            snapshot.folders[key] = directory.appendingPathComponent(used.name)
            for other in sorted where other.name != used.name {
                snapshot.issues.append(.init(folderName: other.name, reason: .duplicate(identifier: used.model.id, usedFolder: used.name)))
            }
        }
        snapshot.models.sort { $0.id < $1.id }
        snapshot.issues.sort { $0.folderName < $1.folderName }
        return snapshot
    }

    /// Lower is better. The extension stays out of the order of names: `My Model 2.fdlm`, a copy made in Files, would come
    /// before `My Model.fdlm` with it.
    private static func preference(_ name: String, for model: LocalModel) -> (Int, String, String) {
        let given = [model.id] + packageNames(for: model)
        let stem = LocalModel.isPackageName(name) ? (name as NSString).deletingPathExtension : name
        return (given.firstIndex(of: name) ?? given.count, stem, name)
    }

    static func isDirectory(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }
}

// MARK: - Packages

extension LocalModelFolders {
    /// The names a package of this model gets: the second one when something else has the first.
    static func packageNames(for model: LocalModel) -> [String] {
        let stem = model.model_identifier.isEmpty ? "" : model.scopelessModelName.fileNameStem()
        guard !stem.isEmpty else { return [] }
        return [stem, "\(stem) (\(String(model.id.prefix(8)).lowercased().fileNameStem()))"].map { "\($0).\(LocalModel.packageExtension)" }
    }

    /// What the folder of a model that is about to be installed is called: a name nothing else in the directory has. Throws
    /// where 5.x looks too, when something else has the only name it leaves alone.
    func folderName(for model: LocalModel) throws -> String {
        let taken = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        let names = (namesPackages ? Self.packageNames(for: model) : []) + [model.id]
        if let name = names.first(where: { name in !taken.contains { $0.caseInsensitiveCompare(name) == .orderedSame } }) { return name }
        guard namesPackages else {
            throw NSError.localized(String(localized: "A folder named “\(model.id)” already exists and does not contain this model. It was not changed."), domain: "ModelManager", code: 2)
        }
        return UUID().uuidString
    }

    /// The folder a new copy of the model takes the place of. Also one that lost its content, if nothing else is in it.
    func replaceableFolder(for identifier: String) -> URL? {
        let key = identifier.lowercased()
        let snapshot = refresh()
        return snapshot.folders[key] ?? snapshot.issues.lazy
            .filter { $0.reason == .missingContent }
            .map { self.directory.appendingPathComponent($0.folderName) }
            .first { folder in
                Self.readModel(in: folder)?.id.lowercased() == key && Self.pathsBesideManifest(in: folder)?.isEmpty == true
            }
    }

    /// Calls the folders that are still called after their identifier after their model, and returns how many. Runs before
    /// anything uses a model.
    ///
    /// A folder that cannot be renamed works as it is. Two folders with the same model stay as they are too: their names
    /// decide which one is used.
    func adoptPackageNames() -> Int {
        guard namesPackages else { return 0 }
        let fm = FileManager.default
        let names = (try? fm.contentsOfDirectory(atPath: directory.path)) ?? []
        guard names.contains(where: { !$0.hasPrefix(".") && !LocalModel.isPackageName($0) }) else { return 0 }

        let snapshot = read()
        let doubled = Set(snapshot.issues.compactMap { issue -> String? in
            guard case let .duplicate(identifier, _) = issue.reason else { return nil }
            return identifier
        })
        var count = 0
        for model in snapshot.models where !doubled.contains(model.id) {
            guard let folder = snapshot.folders[model.id.lowercased()], folder.lastPathComponent == model.id else { continue }
            guard let name = try? folderName(for: model), LocalModel.isPackageName(name) else { continue }
            do {
                try fm.moveItem(at: folder, to: directory.appendingPathComponent(name))
                count += 1
            } catch { log(.error, "local model folder \(model.id) keeps its name: \(error.logCode)") }
        }
        if count > 0 { log(.info, "named \(count) local model folders after their models") }
        return count
    }

    /// Where the model is in an unzipped archive: at the top, as 5.x and earlier versions of 6.0 exported it, or in the only
    /// folder there is.
    static func packageRoot(inArchive folder: URL) -> URL? {
        let fm = FileManager.default
        if fm.fileExists(atPath: manifestURL(in: folder).path) { return folder }
        // Finder adds `__MACOSX` when it zips.
        let folders = ((try? fm.contentsOfDirectory(atPath: folder.path)) ?? [])
            .filter { !$0.hasPrefix(".") && $0 != "__MACOSX" }
            .map { folder.appendingPathComponent($0) }
            .filter(isDirectory)
        return folders.count == 1 ? folders[0] : nil
    }

    static var incompleteError: NSError {
        .localized(String(localized: "The model package is not complete. If it is in iCloud Drive, wait until it has been downloaded and try again."), domain: "ModelManager", code: 3)
    }

    /// Every file and folder in `folder` by its path, with the size of a file. Hidden ones do not count: Finder and disks of
    /// other systems add and lose them. Throws `incompleteError` when another one is still in iCloud.
    static func files(in folder: URL) throws -> [String: Int64] {
        // A folder that cannot be opened must not look empty.
        func isListed(_ folder: URL) -> Bool { access(folder.path, R_OK) == 0 }
        guard isListed(folder) else { throw CocoaError(.fileReadNoPermission) }
        var files: [String: Int64] = [:]
        for path in try FileManager.default.subpathsOfDirectory(atPath: folder.path) {
            var names = path.components(separatedBy: "/")
            // iCloud hides a file it has not downloaded yet.
            let awaited = DataAreaItems.placeholderTarget(names[names.count - 1])
            if let awaited { names[names.count - 1] = awaited }
            guard !names.contains(where: { $0.hasPrefix(".") }) else { continue }
            let url = folder.appendingPathComponent(path)
            var info = stat()
            guard lstat(url.path, &info) == 0 else { throw CocoaError(.fileReadUnknown) }
            guard awaited == nil, info.st_flags & UInt32(SF_DATALESS) == 0 else { throw incompleteError }
            let isFolder = info.st_mode & S_IFMT == S_IFDIR
            guard !isFolder || isListed(url) else { throw CocoaError(.fileReadNoPermission) }
            files[path] = isFolder ? 0 : Int64(info.st_size)
        }
        return files
    }

    /// What is in the folder of a model apart from its manifest, `nil` when that cannot be told. Only the hidden files Finder
    /// and disks of other systems add do not count here: this decides whether something of the person's would be deleted.
    private static func pathsBesideManifest(in model: URL) -> [String]? {
        try? FileManager.default.subpathsOfDirectory(atPath: model.path).filter { path in
            let name = (path as NSString).lastPathComponent
            return name != ".DS_Store" && !name.hasPrefix("._") && path != "manifest" && path != "manifest/info.plist"
        }
    }

    /// Whether the content of a model is gone or empty in places, and otherwise the same as in `package`, with nothing else in
    /// its folder. Throws when `package` cannot be listed.
    static func hasLostFiles(_ model: URL, besides package: URL) throws -> Bool {
        let whole = try files(in: contentURL(in: package))
        guard let paths = pathsBesideManifest(in: model), paths.allSatisfy({ $0 == "content" || $0.hasPrefix("content/") }) else { return false }
        // Without the folder everything is lost. What cannot be listed may be anything.
        guard !paths.isEmpty else { return true }
        guard let here = try? files(in: contentURL(in: model)) else { return false }
        return here != whole && here.allSatisfy { path, size in whole[path].map { size == 0 || size == $0 } ?? false }
    }

    /// Whether both folders have the same files, byte for byte. The manifest may differ: it has the settings of the model.
    static func haveSameFiles(_ one: URL, _ other: URL) -> Bool {
        let manifest = "manifest/info.plist"
        guard var here = try? files(in: one), var there = try? files(in: other) else { return false }
        (here[manifest], there[manifest]) = (nil, nil)
        return here == there && here.keys.allSatisfy { path in
            let (first, second) = (one.appendingPathComponent(path), other.appendingPathComponent(path))
            return isDirectory(first) || FileManager.default.contentsEqual(atPath: first.path, andPath: second.path)
        }
    }
}
