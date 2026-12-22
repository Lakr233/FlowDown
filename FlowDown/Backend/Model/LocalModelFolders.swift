import CryptoKit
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
        case let .duplicate(identifier, usedFolder): "duplicate of \(identifier), using \(usedFolder)"
        }
    }
}

/// Finds the installed models and remembers which folder holds which identifier.
///
/// The identifier comes from the manifest, so a renamed folder is still the same model.
/// Nothing here writes to, moves or removes anything in the model directory.
final class LocalModelFolders: Sendable {
    struct Snapshot: Equatable {
        var models: [LocalModel] = []
        /// Keyed by lowercased identifier, the way models are looked up.
        var folders: [String: URL] = [:]
        var issues: [LocalModelIssue] = []
    }

    let directory: URL
    private let latest = OSAllocatedUnfairLock(uncheckedState: Snapshot())

    private let log: @Sendable (LogLevel, String) -> Void

    init(
        directory: URL,
        log: @escaping @Sendable (LogLevel, String) -> Void = { level, message in
            if level == .error { Logger.model.errorFile(message) } else { Logger.model.infoFile(message) }
        },
    ) {
        self.directory = directory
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
            log(.error, "local model folder not usable, kept on disk: \(issue.folderName): \(issue.reason)")
        }
        for issue in previous.issues where !snapshot.issues.contains(issue) {
            log(.info, "local model folder issue cleared: \(issue.folderName): \(issue.reason)")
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
        struct Identity: Decodable { var id: String? }
        let decoder = PropertyListDecoder()
        guard let data = try? Data(contentsOf: manifestURL(in: folder)),
              var model = try? decoder.decode(LocalModel.self, from: data),
              let identity = try? decoder.decode(Identity.self, from: data)
        else { return nil }
        // LocalModel makes up a random identifier when the manifest has none.
        if identity.id?.isEmpty ?? true { model.id = derivedIdentifier(for: model) }
        return model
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
            let sorted = group.sorted { $0.name < $1.name }
            let used = sorted.first { $0.name == $0.model.id } ?? sorted[0]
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

    private static func isDirectory(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }
}
