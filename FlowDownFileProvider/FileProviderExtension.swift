import FileProvider
import Foundation
import UniformTypeIdentifiers

/// Shows FlowDown's shared folder as a location in the Files app.
///
/// This is a non-replicated provider on purpose: the files are ordinary local files in the App Group container
/// that the app reads and writes directly, so there is nothing to download, upload or keep in a second copy.
/// Every item is a real file at `urlForItem(withPersistentIdentifier:)`, and identifiers are paths inside the
/// folder, so they never need a database of their own.
final class FileProviderExtension: NSFileProviderExtension {
    private let folder: SharedFilesFolder
    private let rootName: String

    override init() {
        let storage = NSFileProviderManager.default.documentStorageURL
        let root = storage.appendingPathComponent(SharedFiles.domainPath, isDirectory: true)
        _ = try? SharedFiles.prepareFolder(at: root)
        folder = SharedFilesFolder(root: root)
        rootName = SharedFiles.displayName(bundle: .main)
        super.init()
    }

    private var manager: NSFileProviderManager {
        domain.flatMap { NSFileProviderManager(for: $0) } ?? .default
    }

    // MARK: Items and URLs

    override func item(for identifier: NSFileProviderItemIdentifier) throws -> NSFileProviderItem {
        guard let path = SharedFilesIdentifiers.path(for: identifier), let entry = try? folder.entry(for: path) else {
            throw NSError.fileProviderErrorForNonExistentItem(withIdentifier: identifier)
        }
        return FileProviderItem(entry: entry, rootName: rootName)
    }

    override func urlForItem(withPersistentIdentifier identifier: NSFileProviderItemIdentifier) -> URL? {
        SharedFilesIdentifiers.path(for: identifier).flatMap { folder.url(for: $0) }
    }

    override func persistentIdentifierForItem(at url: URL) -> NSFileProviderItemIdentifier? {
        folder.identifier(for: url).map { SharedFilesIdentifiers.itemIdentifier(for: $0) }
    }

    override func providePlaceholder(at url: URL, completionHandler: @escaping @Sendable ((any Error)?) -> Void) {
        guard let identifier = persistentIdentifierForItem(at: url) else {
            completionHandler(NSFileProviderError(.noSuchItem))
            return
        }
        do {
            let item = try item(for: identifier)
            let placeholderURL = NSFileProviderManager.placeholderURL(for: url)
            try FileManager.default.createDirectory(at: placeholderURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try NSFileProviderManager.writePlaceholder(at: placeholderURL, withMetadata: item)
            completionHandler(nil)
        } catch {
            completionHandler(error)
        }
    }

    /// The file is always on disk already, so there is nothing to fetch.
    override func startProvidingItem(at url: URL, completionHandler: @escaping @Sendable ((any Error)?) -> Void) {
        completionHandler(FileManager.default.fileExists(atPath: url.path) ? nil : NSFileProviderError(.noSuchItem))
    }

    /// The file on disk is the user's only copy, so it stays where it is.
    override func stopProvidingItem(at _: URL) {}

    /// Another app saved changes to a file in place: refresh its folder in Files.
    override func itemChanged(at url: URL) {
        guard let identifier = folder.identifier(for: url) else { return }
        signalChanges(in: [SharedFilesFolder.parentIdentifier(of: identifier)])
    }

    // MARK: Enumeration

    override func enumerator(for containerItemIdentifier: NSFileProviderItemIdentifier) throws -> NSFileProviderEnumerator {
        if containerItemIdentifier == .workingSet {
            return FileProviderEnumerator(scope: .workingSet, folder: folder, rootName: rootName)
        }
        guard let path = SharedFilesIdentifiers.path(for: containerItemIdentifier), let entry = try? folder.entry(for: path) else {
            throw NSError.fileProviderErrorForNonExistentItem(withIdentifier: containerItemIdentifier)
        }
        let manager = self.manager
        return FileProviderEnumerator(
            scope: entry.isDirectory ? .container(path) : .document(path),
            folder: folder,
            rootName: rootName,
            onChange: { manager.signalEnumerator(for: containerItemIdentifier) { _ in } },
        )
    }

    // MARK: Actions

    override func importDocument(
        at fileURL: URL,
        toParentItemIdentifier parentItemIdentifier: NSFileProviderItemIdentifier,
        completionHandler: @escaping @Sendable (NSFileProviderItem?, (any Error)?) -> Void,
    ) {
        apply(changing: [parentItemIdentifier], completionHandler: completionHandler) { folder in
            guard let parent = SharedFilesIdentifiers.path(for: parentItemIdentifier) else { throw SharedFilesError.noSuchItem(parentItemIdentifier.rawValue) }
            let accessing = fileURL.startAccessingSecurityScopedResource()
            defer { if accessing { fileURL.stopAccessingSecurityScopedResource() } }
            return try folder.importItem(at: fileURL, into: parent)
        }
    }

    override func createDirectory(
        withName directoryName: String,
        inParentItemIdentifier parentItemIdentifier: NSFileProviderItemIdentifier,
        completionHandler: @escaping @Sendable (NSFileProviderItem?, (any Error)?) -> Void,
    ) {
        apply(changing: [parentItemIdentifier], completionHandler: completionHandler) { folder in
            guard let parent = SharedFilesIdentifiers.path(for: parentItemIdentifier) else { throw SharedFilesError.noSuchItem(parentItemIdentifier.rawValue) }
            return try folder.createDirectory(named: directoryName, in: parent)
        }
    }

    override func renameItem(
        withIdentifier itemIdentifier: NSFileProviderItemIdentifier,
        toName itemName: String,
        completionHandler: @escaping @Sendable (NSFileProviderItem?, (any Error)?) -> Void,
    ) {
        let path = SharedFilesIdentifiers.path(for: itemIdentifier)
        let parent = path.map { SharedFilesIdentifiers.itemIdentifier(for: SharedFilesFolder.parentIdentifier(of: $0)) } ?? .rootContainer
        apply(changing: [parent], completionHandler: completionHandler) { folder in
            guard let path else { throw SharedFilesError.noSuchItem(itemIdentifier.rawValue) }
            let entry = try folder.rename(path, to: itemName)
            self.removePlaceholder(for: path)
            return entry
        }
    }

    override func reparentItem(
        withIdentifier itemIdentifier: NSFileProviderItemIdentifier,
        toParentItemWithIdentifier parentItemIdentifier: NSFileProviderItemIdentifier,
        newName: String?,
        completionHandler: @escaping @Sendable (NSFileProviderItem?, (any Error)?) -> Void,
    ) {
        let path = SharedFilesIdentifiers.path(for: itemIdentifier)
        let oldParent = path.map { SharedFilesIdentifiers.itemIdentifier(for: SharedFilesFolder.parentIdentifier(of: $0)) } ?? .rootContainer
        apply(changing: [oldParent, parentItemIdentifier], completionHandler: completionHandler) { folder in
            guard let path, let parent = SharedFilesIdentifiers.path(for: parentItemIdentifier) else {
                throw SharedFilesError.noSuchItem(itemIdentifier.rawValue)
            }
            let entry = try folder.move(path, to: parent, newName: newName)
            self.removePlaceholder(for: path)
            return entry
        }
    }

    override func deleteItem(withIdentifier itemIdentifier: NSFileProviderItemIdentifier, completionHandler: @escaping @Sendable ((any Error)?) -> Void) {
        guard let path = SharedFilesIdentifiers.path(for: itemIdentifier) else {
            completionHandler(NSError.fileProviderErrorForNonExistentItem(withIdentifier: itemIdentifier))
            return
        }
        do {
            try folder.delete(path)
            removePlaceholder(for: path)
            completionHandler(nil)
            signalChanges(in: [SharedFilesFolder.parentIdentifier(of: path)])
        } catch {
            completionHandler(mapError(error, item: itemIdentifier))
        }
    }

    /// Recents, tags and favorites are not stored; the item is returned unchanged so Files carries on.
    override func setLastUsedDate(
        _: Date?,
        forItemIdentifier itemIdentifier: NSFileProviderItemIdentifier,
        completionHandler: @escaping @Sendable (NSFileProviderItem?, (any Error)?) -> Void,
    ) {
        returnItem(itemIdentifier, completionHandler: completionHandler)
    }

    override func setTagData(
        _: Data?,
        forItemIdentifier itemIdentifier: NSFileProviderItemIdentifier,
        completionHandler: @escaping @Sendable (NSFileProviderItem?, (any Error)?) -> Void,
    ) {
        returnItem(itemIdentifier, completionHandler: completionHandler)
    }

    override func setFavoriteRank(
        _: NSNumber?,
        forItemIdentifier itemIdentifier: NSFileProviderItemIdentifier,
        completionHandler: @escaping @Sendable (NSFileProviderItem?, (any Error)?) -> Void,
    ) {
        returnItem(itemIdentifier, completionHandler: completionHandler)
    }

    // MARK: Helpers

    private func returnItem(_ identifier: NSFileProviderItemIdentifier, completionHandler: @escaping @Sendable (NSFileProviderItem?, (any Error)?) -> Void) {
        do {
            try completionHandler(item(for: identifier), nil)
        } catch {
            completionHandler(nil, error)
        }
    }

    private func apply(
        changing containers: [NSFileProviderItemIdentifier],
        completionHandler: @escaping @Sendable (NSFileProviderItem?, (any Error)?) -> Void,
        _ operation: (SharedFilesFolder) throws -> SharedFilesEntry,
    ) {
        do {
            let entry = try operation(folder)
            completionHandler(FileProviderItem(entry: entry, rootName: rootName), nil)
            signalChanges(in: containers.compactMap { SharedFilesIdentifiers.path(for: $0) })
        } catch {
            completionHandler(nil, mapError(error, item: nil))
        }
    }

    private func mapError(_ error: Error, item: NSFileProviderItemIdentifier?) -> Error {
        switch error {
        case let SharedFilesError.collision(existing):
            if let existingItem = try? self.item(for: SharedFilesIdentifiers.itemIdentifier(for: existing)) {
                return NSError.fileProviderErrorForCollision(with: existingItem)
            }
            return NSFileProviderError(.filenameCollision)
        case let SharedFilesError.noSuchItem(identifier):
            return NSError.fileProviderErrorForNonExistentItem(withIdentifier: item ?? NSFileProviderItemIdentifier(identifier))
        case SharedFilesError.notADirectory:
            return NSFileProviderError(.noSuchItem)
        case SharedFilesError.invalidName, SharedFilesError.invalidDestination:
            return CocoaError(.fileWriteInvalidFileName)
        default:
            return error
        }
    }

    private func removePlaceholder(for path: String) {
        guard let url = folder.url(for: path) else { return }
        try? FileManager.default.removeItem(at: NSFileProviderManager.placeholderURL(for: url))
    }

    /// Tells Files to refresh the given folders and the working set.
    private func signalChanges(in paths: [String]) {
        let manager = self.manager
        for path in Set(paths) {
            manager.signalEnumerator(for: SharedFilesIdentifiers.itemIdentifier(for: path)) { _ in }
        }
        manager.signalEnumerator(for: .workingSet) { _ in }
    }
}
