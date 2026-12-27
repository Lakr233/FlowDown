import Foundation

/// Removes one of several files with the same conversation, the one the person deleted in Files. The conversation stays, so
/// no deletion marker is written: a marker ends every file of its conversation, on every device. What only that file has goes
/// into one that stays first. Coordinated, off the main thread; stopped anywhere, it can run again.
public enum FilesExtraCopy {
    /// The other files with the conversation.
    public struct Others: Equatable, Sendable {
        public var here: [URL] = []
        /// Told by their names: what they hold can only be read once they are downloaded.
        public var notDownloaded: [URL] = []
        public var isEmpty: Bool { here.isEmpty && notDownloaded.isEmpty }

        public init() {}
    }

    public enum Outcome: Equatable, Sendable {
        case merged(into: URL)
        /// This has to be downloaded first.
        case notDownloaded(URL)
    }

    /// The files with the conversation under `root`, without the one at `path`, those the app named first. Throws when it
    /// cannot be told now: a conversation's only file is deleted in another way.
    public static func others(of conversationId: String, besides path: String, root: URL) throws -> Others {
        try DataAreaItems.withoutMaterializing {
            let id = conversationId.lowercased(), shortId = ConversationPackage.shortId(conversationId)
            var found: [(url: URL, path: String, isAppNamed: Bool)] = []
            for month in try items(in: root) where month.isDirectory && month.status == .downloaded {
                for day in try items(in: month.url) where day.isDirectory && day.status == .downloaded {
                    for item in try items(in: day.url) where item.url.pathExtension == ConversationFileFormat.packageExtension {
                        let other = "\(month.name)/\(day.name)/\(item.name)"
                        let name = item.url.deletingPathExtension().lastPathComponent
                        let isAppNamed = ConversationPackage.isAppGivenName(name)
                        guard other != path, !isAppNamed || name.hasSuffix(shortId) else { continue }
                        found.append((root.appendingPathComponent(other, isDirectory: true), other, isAppNamed))
                    }
                }
            }
            var others = Others()
            for (url, path, _) in found.sorted(by: { $0.isAppNamed != $1.isAppNamed ? $0.isAppNamed : $0.path < $1.path }) {
                let mayBeOne = path.contains(shortId)
                switch FDConvStore.packageStatus(of: url) {
                case .missing: continue
                case .notDownloaded: if mayBeOne { others.notDownloaded.append(url) }
                case .downloaded:
                    if let other = FDConvStore.conversationId(ofPackage: url) {
                        if other == id { others.here.append(url) }
                    } else if mayBeOne {
                        // Without a header it is no conversation's. One that cannot be read now may be this one's.
                        _ = try DataAreaFiles.read(ConversationPackage.jsonlURL(package: url))
                    }
                }
            }
            return others
        }
    }

    /// Merges the file into one of `others`, which are not empty, then removes it. Throws, with both files still there, when
    /// one of them is damaged or cannot be written. `versions`: where the file's conflict versions are.
    public static func remove(_ package: URL, others: Others, versions: (any DataAreaVersionProvider)? = nil) throws -> Outcome {
        guard !others.here.isEmpty else { return .notDownloaded(others.notDownloaded.first ?? package) }
        let target = try firstWhole(of: others.here)
        // They would go with the file.
        if let versions { try ConversationConflicts.resolve(package: package, versions: versions) }
        if let missing = try attachments(of: package).first(where: { $0.status == .notDownloaded && !hasAttachment($0.name, in: target) }) {
            return .notDownloaded(missing.url)
        }
        if let missingUserFile = try ConversationPackage.undownloadedFiles(in: package).first {
            return .notDownloaded(missingUserFile)
        }

        let staged = FileManager.default.temporaryDirectory
            .appendingPathComponent("extra-\(UUID().uuidString).\(ConversationFileFormat.packageExtension)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: staged) }
        _ = try DataAreaFiles.reading(package) { try FilesCopy.clonePackage($0, to: staged) }
        let merged = try FilesConversationChange.contents(ofPackage: staged).data
        try DataAreaFiles.writing(target, options: .forMerging) { actual in
            // The merge would make it again.
            guard FDConvStore.packageStatus(of: actual) == .downloaded else { throw changed(target) }
            try FilesConversationChange.merge(staged, into: actual)
        }
        try DataAreaFiles.writing(package, options: .forDeleting) { actual in
            let jsonl = ConversationPackage.jsonlURL(package: actual)
            // Something may have come since it was read, or iCloud took the other file away. The next time sees that too.
            let there = DataAreaItems.withoutMaterializing { try? Data(contentsOf: ConversationPackage.jsonlURL(package: target)) }
            let expired = AttachmentCleanup.expired(merging: [merged, there].compactMap(\.self), in: target)
            guard try Data(contentsOf: jsonl) == merged, holds(merged, in: target),
                  try attachments(of: actual).allSatisfy({ expired.contains($0.name) || hasAttachment($0.name, in: target) }),
                  ConversationPackage.filesAreContained(from: actual, in: target),
                  [actual, jsonl].allSatisfy({ versions?.conflictVersions(of: $0).isEmpty ?? true })
            else { throw changed(package) }
            try FileManager.default.removeItem(at: actual)
        }
        return .merged(into: target)
    }

    private static func firstWhole(of packages: [URL]) throws -> URL {
        var reason: (any Error)?
        for package in packages {
            do {
                _ = try FilesConversationChange.contents(ofPackage: package)
                return package
            } catch { reason = reason ?? error }
        }
        throw reason ?? CocoaError(.fileNoSuchFile)
    }

    /// Whether `package` is there with all that `jsonl` has: merging it again would change nothing.
    private static func holds(_ jsonl: Data, in package: URL) -> Bool {
        DataAreaItems.withoutMaterializing {
            guard FDConvStore.packageStatus(of: package) == .downloaded,
                  let there = try? FilesConversationChange.contents(ofPackage: package).data
            else { return false }
            return (try? ConversationMerge.merge([there, jsonl]).data) == there
        }
    }

    private static func attachments(of package: URL) throws -> [DataAreaItem] {
        try items(in: package.appendingPathComponent(ConversationFileFormat.attachmentsDirectoryName, isDirectory: true)).filter { !$0.isDirectory }
    }

    /// The names are content hashes, so one with the same name is the same.
    private static func hasAttachment(_ name: String, in package: URL) -> Bool {
        DataAreaItems.status(of: ConversationPackage.attachmentURL(package: package, fileName: name)) != .missing
    }

    /// Empty for a folder that is not there. One that cannot be listed is not taken for empty.
    private static func items(in folder: URL) throws -> [DataAreaItem] {
        do { return try DataAreaItems.contents(of: folder) } catch CocoaError.fileReadNoSuchFile { return [] }
    }

    private static func changed(_ package: URL) -> CocoaError { CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: package.path]) }
}
