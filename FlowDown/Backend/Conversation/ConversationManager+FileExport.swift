import Foundation
import os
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
        guard ConversationIndex.packagePath(fromPlaceholderId: identifier) != nil, let packagePath else { return identifier }
        return await self.identifier(ofPackageAt: packagePath, replacing: identifier) ?? identifier
    }

    /// The id of the conversation in the package at `path`, once the list has it as it is now. Nil when it cannot be read there.
    private func identifier(ofPackageAt path: String, replacing placeholder: Conversation.ID? = nil) async -> Conversation.ID? {
        guard let reconciler = files.activeReconciler else { return nil }
        let package = reconciler.area.conversationsURL.appendingPathComponent(path, isDirectory: true)
        return await withCheckedContinuation { continuation in
            reconciler.reconcilePackage(at: package, replacingPlaceholderId: placeholder) { result in
                if case let .indexed(id, _) = result { continuation.resume(returning: id) } else { continuation.resume(returning: nil) }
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
    nonisolated(unsafe) static var inboxURL = URL.documentsDirectory.appendingPathComponent("Inbox", isDirectory: true)
    private static var filesBeingOpened: Set<String> = []
    /// Files opened are counted: what was opened before "Erase All Data" was tapped is not taken in after it.
    private(set) static var lastOpening = 0
    private static var lastErasedOpening = 0

    private static func nextOpening() -> Int {
        lastOpening += 1
        return lastOpening
    }

    static func endOpenings(upTo opening: Int) { lastErasedOpening = max(lastErasedOpening, opening) }

    private static func checkIsNotErased(_ opening: Int) throws {
        guard opening > lastErasedOpening else { throw CancellationError() }
    }

    /// How much more iOS lets the app use before it ends it. 0: not known. Tests replace it.
    nonisolated(unsafe) static var availableMemory: () -> Int = {
        #if targetEnvironment(macCatalyst)
            0
        #else
            os_proc_available_memory()
        #endif
    }

    /// Takes in what could not be when it was shared, while something was still in iCloud: nobody else can reach it there. After
    /// the files this launch opens. Not into an iCloud that was emptied while a reset waits for an answer: the next launch does.
    /// What the app was reading when it ended goes to `visibleFolder`: it may have ended because of that. So does what is damaged: the
    /// person is not there to be told, as when opening it. Gives what is there now.
    @discardableResult
    func importConversationFilesLeftInInbox(visibleFolder: URL? = ModelManager.visibleFolder) async -> [ConversationFileKeptError] {
        #if targetEnvironment(macCatalyst)
            return []
        #else
            let opening = Self.nextOpening()
            await conversationFilesListed()
            let files = await Task.detached { () -> [URL] in
                guard !ICloudResetRun.holdsWhatIsHere else { return [] }
                do { try DataEraser.eraseIncomingOfClosedErase() } catch {
                    Logger.app.errorFile("what is left in the inbox waits, cannot tell what was erased: \(error.logCode)")
                    return []
                }
                return (try? FileManager.default.contentsOfDirectory(at: Self.inboxURL, includingPropertiesForKeys: nil)) ?? []
            }.value
            var kept: [ConversationFileKeptError] = []
            for file in files where file.pathExtension.lowercased() == ConversationFileFormat.packageExtension && !Self.filesBeingOpened.contains(file.lastPathComponent) {
                if await Task.detached(operation: { Self.isMarkedAsBeingRead(file) }).value {
                    Logger.app.errorFile("the app ended while it read a conversation file, not read again")
                    if let moved = await Task.detached(operation: { Self.moveToFiles(file, visibleFolder) }).value { kept.append(moved) }
                    continue
                }
                do { _ = try await importConversationFile(at: file, opening: opening, isLeft: true, visibleFolder: visibleFolder) } catch {
                    Logger.app.errorFile("a conversation file left in the inbox cannot be taken in: \(error.logCode)")
                    if let error = error as? ConversationFileKeptError { kept.append(error) }
                }
            }
            return kept
        #endif
    }

    /// The id to show for a `.fdconv` that was opened. FlowDown's own in Files only says which conversation it is: what is in it can
    /// be older than the conversation, or left from one deleted since, so nothing of it is read or taken in.
    func openConversationFile(at url: URL, visibleFolder: URL? = ModelManager.visibleFolder) async throws -> Conversation.ID {
        // Before the first wait: an erase tapped from here on counts for it, and the look into the inbox leaves it alone.
        let opening = Self.nextOpening()
        Self.filesBeingOpened.insert(url.lastPathComponent)
        defer { Self.filesBeingOpened.remove(url.lastPathComponent) }
        #if !targetEnvironment(macCatalyst)
            if let path = await Task.detached(priority: .userInitiated, operation: { Self.conversationPath(ofOwnFile: url) }).value {
                await conversationFilesListed()
                let index = files.activeReconciler?.index
                let entry = await Task.detached(priority: .userInitiated) { (try? index?.entry(packagePath: path)) ?? nil }.value
                if let entry { return entry.id }
                var id: Conversation.ID?
                if !path.isEmpty {
                    // Put into Files a moment ago: the app takes it in first, one deleted here before under another id.
                    await FilesRequestRunner.shared.run(waitingAtMost: 10)
                    id = await identifier(ofPackageAt: FilesRequestRunner.shared.importedPath(of: path) ?? path)
                }
                // One that is gone is not found under this id either.
                return id ?? ConversationIndex.placeholderId(forPackagePath: path)
            }
        #endif
        return try await importConversationFile(at: url, opening: opening, visibleFolder: visibleFolder)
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

    /// Takes the conversation of a `.fdconv` in, and gives its id: what is new of one that is here, one that was deleted here, or
    /// went on differently elsewhere, as a new one. One that is too large to be read goes from the inbox to `visibleFolder` (`ConversationFileKeptError`).
    func importConversationFile(at url: URL, visibleFolder: URL? = ModelManager.visibleFolder) async throws -> Conversation.ID {
        try await importConversationFile(at: url, opening: Self.nextOpening(), visibleFolder: visibleFolder)
    }

    private func importConversationFile(at url: URL, opening: Int, isLeft: Bool = false, visibleFolder: URL?) async throws -> Conversation.ID {
        Self.filesBeingOpened.insert(url.lastPathComponent)
        defer { Self.filesBeingOpened.remove(url.lastPathComponent) }
        let isInInbox = Self.isInInbox(url)
        do {
            let copy = try await Task.detached(priority: .userInitiated) { try Self.takeCopy(of: url) }.value
            defer { Task.detached { try? FileManager.default.removeItem(at: copy.deletingLastPathComponent()) } }
            await conversationFilesListed()

            var waitedFor: URL?
            while true {
                // Not while the data area is switched.
                let step = try await DataAreaSwitchCoordinator.shared.runSerializedOperation {
                    try await Self.checkIsNotErased(opening)
                    guard let area = FDConvDataArea.activeArea else {
                        throw NSError.localized(String(localized: "Unknown Error"), domain: "ConversationManager", code: 500)
                    }
                    return try await Task.detached(priority: .userInitiated) {
                        if isInInbox { Self.markAsBeingRead(url) }
                        let step = try FilesConversationChange.importPackage(copy, into: area)
                        // The app may be closed while this waits.
                        if isInInbox, case .notDownloaded = step { Self.removeMark(from: url) }
                        return (area, step)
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
                    if isInInbox { await Task.detached { try? FileManager.default.removeItem(at: url) }.value }
                    return imported.conversationId
                }
            }
        } catch {
            let kept = await Task.detached { () -> ConversationFileKeptError? in
                guard isInInbox else { return nil }
                switch error {
                // It never can be taken in.
                case is FilesChangeError, is ConversationMerge.MergeError:
                    if isLeft { return Self.moveToFiles(url, visibleFolder) }
                    try? FileManager.default.removeItem(at: url)
                case CocoaError.fileReadTooLarge: return Self.moveToFiles(url, visibleFolder)
                // Whoever shared it may have no other.
                default: Self.removeMark(from: url)
                }
                return nil
            }.value
            try Self.checkIsNotErased(opening)
            if let kept { throw kept }
            throw Self.explained(error)
        }
    }

    private nonisolated static func isInInbox(_ url: URL) -> Bool {
        #if targetEnvironment(macCatalyst)
            false
        #else
            url.deletingLastPathComponent().resolvingSymlinksInPath().path == inboxURL.resolvingSymlinksInPath().path
        #endif
    }

    /// On a file in the inbox for as long as it is read. It is still there when the app ends meanwhile.
    private nonisolated static let readingMark = "wiki.qaq.flowdown.reading"

    private nonisolated static func markAsBeingRead(_ file: URL) { setxattr(file.path, readingMark, "1", 1, 0, 0) }
    private nonisolated static func removeMark(from file: URL) { removexattr(file.path, readingMark, 0) }
    private nonisolated static func isMarkedAsBeingRead(_ file: URL) -> Bool { getxattr(file.path, readingMark, nil, 0, 0, 0) > 0 }

    /// There the person can open it again, or delete it. Nil, and a mark stays, when it cannot be moved.
    private nonisolated static func moveToFiles(_ file: URL, _ folder: URL?) -> ConversationFileKeptError? {
        guard let folder, let name = ModelManager.makeVisible(file, in: folder) else { return nil }
        removeMark(from: folder.appendingPathComponent(name))
        return ConversationFileKeptError(fileName: name)
    }

    /// The package copied out of reach of whoever handed it over.
    private nonisolated static func takeCopy(of url: URL) throws -> URL {
        let isScoped = url.startAccessingSecurityScopedResource()
        defer { if isScoped { url.stopAccessingSecurityScopedResource() } }
        let folder = disposableResourcesDir.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let hasPackageExt = url.pathExtension.lowercased() == ConversationFileFormat.packageExtension
        let copy = hasPackageExt
            ? folder.appendingPathComponent("conversation").appendingPathExtension(ConversationFileFormat.packageExtension)
            : folder.appendingPathComponent("conversation", isDirectory: true)
        do {
            try DataAreaFiles.reading(url) {
                guard isReadable(package: $0) else { throw CocoaError(.fileReadTooLarge, userInfo: [NSFilePathErrorKey: url.path]) }
                try FileManager.default.copyItem(at: $0, to: copy)
            }
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
        return copy
    }

    /// Measured with many short messages: merging a conversation into the one here needs 43 times the size of its file.
    private nonisolated static func isReadable(package: URL) -> Bool {
        let available = availableMemory()
        let size = (try? ConversationPackage.jsonlURL(package: package).resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return available == 0 || size * memoryPerByte < available
    }

    private nonisolated static let memoryPerByte = 45

    /// What the user reads of an error from the conversation files.
    private static func explained(_ error: Error) -> Error {
        let text: String
        switch error {
        case DataAreaError.notDownloaded: text = String(localized: "This conversation is downloading from iCloud. Please try again shortly.")
        case DataAreaError.readOnly: text = String(localized: "Your data was created by a newer version of FlowDown. Update the app to make changes.")
        case is FilesChangeError, is ConversationMerge.MergeError: text = String(localized: "This file is damaged, or it is not a FlowDown conversation.")
        default: return error
        }
        Logger.app.errorFile("conversation file: \(error.logCode)")
        return NSError.localized(text, domain: "ConversationManager", code: 500)
    }
}

/// A conversation file that was too large to be read, or whose reading did not end, and is in Files now.
struct ConversationFileKeptError: LocalizedError {
    let fileName: String

    var errorDescription: String? {
        String(localized: "“\(fileName)” could not be opened. It may be too large. It is now in the FlowDown folder in the Files app, where you can open it again or delete it.")
    }
}
