import Foundation

/// The file of a conversation for the user: a copy of its package, whole or not at all.
public enum ConversationPackageExport {
    /// Copies the conversation's package to `copy`, behind every write handed over before: the same lines, and the files they
    /// name. Throws `DataAreaError.notDownloaded` while something of it is only in iCloud (`download`).
    public static func export(conversationId: String, creation: Date, packagePath: String?, from area: any DataArea, to copy: URL) throws {
        let id = conversationId.lowercased()
        let root = area.conversationsURL
        if let packagePath, !area.access.isReadOnly {
            // A title changed before the file was here.
            try PendingConversationEdits.flushIfDownloaded(conversationId: id, packagePath: packagePath, root: root)
        }
        try DataAreaQueue.conversation(id).run("export the file of conversation \(id)") {
            let package = FDConvStore.locatePackage(conversationId: id, creation: creation, indexedPath: packagePath, root: root)
            guard FDConvStore.packageStatus(of: package) != .missing else {
                throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: package.path])
            }
            if let missing = notDownloaded(in: package).first { throw DataAreaError.notDownloaded(path: missing.path) }
            if !area.access.isReadOnly { try ConversationConflicts.resolve(package: package, versions: area.versions) }
            try FDConvStore.copyPackage(package, to: copy)
        }
    }

    /// Waits until the conversation is here whole. `progress` gets how many of its files came, and how many there are. A file
    /// that takes longer than `limit` ends it with `DataAreaError.notDownloaded`; iCloud goes on with it.
    public static func download(
        conversationId: String, creation: Date, packagePath: String?, from area: any DataArea, limit: TimeInterval,
        progress: @escaping @Sendable (Int, Int) -> Void = { _, _ in },
    ) async throws {
        try await download({
            let package = FDConvStore.locatePackage(conversationId: conversationId, creation: creation, indexedPath: packagePath, root: area.conversationsURL)
            return notDownloaded(in: package)
        }, from: area, limit: limit, progress: progress)
    }

    /// The same for one item: a package, or a file.
    public static func download(_ item: URL, from area: any DataArea, limit: TimeInterval) async throws {
        try await download({
            if item.pathExtension == ConversationFileFormat.packageExtension { return notDownloaded(in: item) }
            return DataAreaItems.status(of: item) == .notDownloaded ? [item] : []
        }, from: area, limit: limit, progress: { _, _ in })
    }

    private static func download(
        _ missing: @escaping @Sendable () -> [URL], from area: any DataArea, limit: TimeInterval, progress: @escaping @Sendable (Int, Int) -> Void,
    ) async throws {
        var asked: Set<URL> = []
        // Once the package is here, it says which files are not.
        while let first = try await offMain(missing).first {
            let files = try await offMain(missing).filter { !asked.contains($0) }
            guard !files.isEmpty else { throw DataAreaError.notDownloaded(path: first.path) }
            let total = asked.count + files.count
            for file in files {
                progress(asked.count, total)
                asked.insert(file)
                let canceller = CoordinationCanceller()
                let end = DispatchWorkItem { canceller.cancel() }
                DispatchQueue.global().asyncAfter(deadline: .now() + limit, execute: end)
                defer { end.cancel() }
                do {
                    // A coordinated read waits for the download.
                    try await offMain { try canceller.run(mayWrite: {}) {
                        try area.startDownloading(file)
                        try DataAreaFiles.reading(file) { _ in }
                    } }
                } catch is CancellationError { throw DataAreaError.notDownloaded(path: file.path) }
            }
        }
    }

    private static func offMain<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(with: Result { try work() }) }
        }
    }

    /// What of a package is only in iCloud. An unused file in `attachments/` may stay there; user files in `files/` never do.
    private static func notDownloaded(in package: URL) -> [URL] {
        DataAreaItems.withoutMaterializing {
            let files = DataAreaPackageDownloads.filesNotDownloaded(in: package)
            let jsonl = ConversationPackage.jsonlURL(package: package).standardizedFileURL
            guard !files.isEmpty else { return DataAreaItems.status(of: package) == .notDownloaded ? [package] : [] }
            guard !files.contains(where: { $0.standardizedFileURL == jsonl }), let data = try? Data(contentsOf: jsonl) else { return files }
            let attachmentsDir = package.appendingPathComponent(ConversationFileFormat.attachmentsDirectoryName, isDirectory: true).standardizedFileURL
            let attachmentFiles = files.filter { $0.deletingLastPathComponent().standardizedFileURL == attachmentsDir }
            let unused = AttachmentCleanup.unused(attachmentFiles.map(\.lastPathComponent), in: .parse(data))
            return files.filter { file in
                file.deletingLastPathComponent().standardizedFileURL != attachmentsDir || !unused.contains(file.lastPathComponent)
            }
        }
    }
}
