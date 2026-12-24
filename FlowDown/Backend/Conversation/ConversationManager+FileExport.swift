import Foundation
import Storage
import ZIPFoundation

/// The file of a conversation, for the user: Export Conversation File, and a `.fdconv` opened with the app.
@MainActor
extension ConversationManager {
    /// The longest wait for one file from iCloud.
    static var conversationDownloadLimit: TimeInterval = 60

    // MARK: Export

    /// A zip with the conversation's `.fdconv` in it, in a folder of its own that the caller removes. Throws rather than leave
    /// out anything there is of it. `report` gets what it waits for.
    func exportConversationFile(identifier: Conversation.ID, report: @escaping @MainActor (String) -> Void = { _ in }) async throws -> URL {
        await conversationFilesListed()
        guard let conversation = conversation(identifier: identifier), let area = FDConvDataArea.activeArea,
              ConversationIndex.packageProblem(ofRowId: identifier) == nil, !DataAreaMigrationCoordinator.shared.isFailedConversation(identifier)
        else { throw NSError.localized(String(localized: "Conversation Not Found"), domain: "ConversationManager", code: 404) }
        let (title, creation, path) = (conversation.title, conversation.creation, files.packagePath(for: identifier))

        do {
            try await ConversationPackageExport.download(
                conversationId: identifier, creation: creation, packagePath: path, from: area, limit: Self.conversationDownloadLimit,
            ) { done, total in
                Task { @MainActor in report(String(localized: "Downloading from iCloud...") + (total > 1 ? " \(done + 1)/\(total)" : "")) }
            }
            let identifier = await identifierOnceDownloaded(identifier, packagePath: path)
            // Opening it writes what a crash left beside the file.
            let session = ConversationSessionManager.shared.session(for: identifier)
            await session.waitUntilOpen()
            if let error = session.engine?.openFailureError() { throw error }
            guard session.currentTask == nil, !ConversationSessionManager.shared.isSessionExecuting(identifier) else {
                throw NSError.localized(String(localized: "A reply is still being received. Export the conversation file once it is complete."), domain: "ConversationManager", code: 409)
            }
            if let error = session.engine?.store.unwrittenError {
                throw NSError.localized(String(localized: "This reply hasn't been saved yet: \(error.localizedDescription)"), domain: "ConversationManager", code: 500)
            }
            report(String(localized: "Exporting..."))
            guard FDConvDataArea.activeArea === area else {
                throw NSError.localized(String(localized: "Conversation Not Found"), domain: "ConversationManager", code: 404)
            }
            let name = Self.conversationFileName(title: self.conversation(identifier: identifier)?.title ?? title)
            return try await Task.detached(priority: .userInitiated) {
                let folder = disposableResourcesDir.appendingPathComponent(UUID().uuidString, isDirectory: true)
                do {
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    let package = folder.appendingPathComponent(name).appendingPathExtension(ConversationFileFormat.packageExtension)
                    try ConversationPackageExport.export(conversationId: identifier, creation: creation, packagePath: path, from: area, to: package)
                    let zip = folder.appendingPathComponent(name).appendingPathExtension("zip")
                    try FileManager.default.zipItem(at: package, to: zip, shouldKeepParent: true, compressionMethod: .deflate)
                    try FileManager.default.removeItem(at: package)
                    return zip
                } catch {
                    try? FileManager.default.removeItem(at: folder)
                    throw error
                }
            }.value
        } catch { throw Self.explained(error) }
    }

    /// The list has a conversation that was never here under a stand-in, until its file says its id.
    private func identifierOnceDownloaded(_ identifier: Conversation.ID, packagePath: String?) async -> Conversation.ID {
        guard ConversationIndex.packagePath(fromPlaceholderId: identifier) != nil, let packagePath, let reconciler = files.activeReconciler else { return identifier }
        let package = reconciler.area.conversationsURL.appendingPathComponent(packagePath, isDirectory: true)
        return await withCheckedContinuation { continuation in
            reconciler.reconcilePackage(at: package, replacingPlaceholderId: identifier) { result in
                if case let .indexed(id, _) = result { continuation.resume(returning: id) } else { continuation.resume(returning: identifier) }
            }
        }
    }

    /// A file name for a title, here and on other systems, with room for an extension.
    nonisolated static func conversationFileName(title: String) -> String {
        let edges = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "."))
        var name = title.components(separatedBy: .controlCharacters).joined(separator: " ").sanitizedFileName.trimmingCharacters(in: edges)
        while name.utf8.count > 120 { name.removeLast() }
        name = name.trimmingCharacters(in: edges)
        return name.isEmpty ? String(localized: "Conversation") : name
    }

    // MARK: Open

    /// Where iOS puts a file shared from another app, for the app to remove. Tests replace it.
    static var inboxURL = URL.documentsDirectory.appendingPathComponent("Inbox", isDirectory: true)
    private static var filesBeingOpened: Set<String> = []

    /// Takes in what could not be when it was shared, while something was still in iCloud: nobody else can reach it there. After
    /// the files this launch opens.
    func importConversationFilesLeftInInbox() async {
        #if !targetEnvironment(macCatalyst)
            await conversationFilesListed()
            let inbox = Self.inboxURL
            let files = await Task.detached { (try? FileManager.default.contentsOfDirectory(at: inbox, includingPropertiesForKeys: nil)) ?? [] }.value
            for file in files where file.pathExtension.lowercased() == ConversationFileFormat.packageExtension && !Self.filesBeingOpened.contains(file.lastPathComponent) {
                do { _ = try await importConversationFile(at: file) } catch {
                    Logger.app.errorFile("a conversation file left in the inbox cannot be taken in: \(error.logCode)")
                }
            }
        #endif
    }

    /// The id to show for a `.fdconv` that was opened. FlowDown's own in Files only says which conversation it is: what is in it can
    /// be older than the conversation, or left from one deleted since, so nothing of it is read or taken in.
    func openConversationFile(at url: URL) async throws -> Conversation.ID {
        #if !targetEnvironment(macCatalyst)
            if let path = await Task.detached(priority: .userInitiated, operation: { Self.conversationPath(ofOwnFile: url) }).value {
                await conversationFilesListed()
                let index = files.activeReconciler?.index
                let entry = await Task.detached(priority: .userInitiated) { (try? index?.entry(packagePath: path)) ?? nil }.value
                // One that is gone is not found under this id either.
                return entry?.id ?? ConversationIndex.placeholderId(forPackagePath: path)
            }
        #endif
        return try await importConversationFile(at: url)
    }

    #if !targetEnvironment(macCatalyst)
        /// The path of the conversation FlowDown shows in Files at this address, empty when that is not known. Nil for a file from
        /// elsewhere.
        private nonisolated static func conversationPath(ofOwnFile url: URL) -> String? {
            guard let containerURL = FDConvDataArea.fileProviderContainerURLProvider() else { return nil }
            let mirror = SharedFiles.mirrorURL(folderURL: SharedFiles.folderURL(containerURL: containerURL))
            guard SharedFilesFolder.normalizedComponents(of: url).starts(with: SharedFilesFolder.normalizedComponents(of: mirror)) else { return nil }
            let identifier = try? String(contentsOf: url.deletingLastPathComponent().appendingPathComponent(SharedFiles.mirrorIdentifierFileName), encoding: .utf8)
            let prefix = FileProviderBridgeContract.conversationPackagePrefix
            guard let identifier, identifier.hasPrefix(prefix) else { return "" }
            return String(identifier.dropFirst(prefix.count))
        }
    #endif

    /// Takes the conversation of a `.fdconv` in, and gives its id: what is new of one that is here, one that was deleted here as
    /// a new one.
    func importConversationFile(at url: URL) async throws -> Conversation.ID {
        Self.filesBeingOpened.insert(url.lastPathComponent)
        defer { Self.filesBeingOpened.remove(url.lastPathComponent) }
        do {
            let copy = try await Task.detached(priority: .userInitiated) { try Self.takeCopy(of: url) }.value
            defer { Task.detached { try? FileManager.default.removeItem(at: copy.deletingLastPathComponent()) } }
            await conversationFilesListed()

            var waitedFor: URL?
            while true {
                // Not while the data area is switched.
                let step = try await DataAreaSwitchCoordinator.shared.runSerializedOperation {
                    guard let area = FDConvDataArea.activeArea else {
                        throw NSError.localized(String(localized: "Unknown Error"), domain: "ConversationManager", code: 500)
                    }
                    return try await Task.detached(priority: .userInitiated) {
                        try (area, FilesConversationChange.importPackage(copy, into: area))
                    }.value
                }
                switch step {
                case let (area, .notDownloaded(item)):
                    guard item != waitedFor else { throw DataAreaError.notDownloaded(path: item.path) }
                    waitedFor = item
                    try await ConversationPackageExport.download(item, from: area, limit: Self.conversationDownloadLimit)
                case let (_, .imported(imported)):
                    await withCheckedContinuation { listed in
                        conversationFileWritten(imported.conversationId, packageURL: imported.package) { listed.resume() }
                    }
                    ConversationSessionManager.shared.cachedSession(for: imported.conversationId)?.engine?.watcher?.check()
                    await Self.removeFromInbox(url)
                    return imported.conversationId
                }
            }
        } catch {
            if error is FilesChangeError || error is ConversationMerge.MergeError { await Self.removeFromInbox(url) }
            throw Self.explained(error)
        }
    }

    /// Only once it is in, or never can be: whoever shared it may have no other.
    private static func removeFromInbox(_ url: URL) async {
        #if !targetEnvironment(macCatalyst)
            let inbox = inboxURL
            await Task.detached {
                guard url.deletingLastPathComponent().resolvingSymlinksInPath().path == inbox.resolvingSymlinksInPath().path else { return }
                try? FileManager.default.removeItem(at: url)
            }.value
        #endif
    }

    /// The package copied out of reach of whoever handed it over.
    private nonisolated static func takeCopy(of url: URL) throws -> URL {
        let isScoped = url.startAccessingSecurityScopedResource()
        defer { if isScoped { url.stopAccessingSecurityScopedResource() } }
        let folder = disposableResourcesDir.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let copy = folder.appendingPathComponent("conversation").appendingPathExtension(ConversationFileFormat.packageExtension)
        do { try DataAreaFiles.reading(url) { try FileManager.default.copyItem(at: $0, to: copy) } } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
        return copy
    }

    /// What the user reads of an error from the conversation files.
    private static func explained(_ error: Error) -> Error {
        let text: String
        switch error {
        case DataAreaError.notDownloaded: text = String(localized: "This conversation is downloading from iCloud. Please try again shortly.")
        case DataAreaError.readOnly: text = String(localized: "Your data was created by a newer version of FlowDown. Update the app to make changes.")
        case is FilesChangeError, is ConversationMerge.MergeError: text = String(localized: "This file is damaged, or it is not a FlowDown conversation.")
        default: return error
        }
        Logger.app.errorFile("conversation file: \(error)")
        return NSError.localized(text, domain: "ConversationManager", code: 500)
    }
}
