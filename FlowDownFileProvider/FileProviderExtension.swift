import Dispatch
import FileProvider
import Foundation
import UniformTypeIdentifiers

/// Shows FlowDown's shared folder plus mapped Conversations, Cloud Models, and Local Models in the Files app.
///
/// Existing shared folder items (`导出`, `生成的图片`, user files) continue to live directly at
/// `<documentStorageURL>/FlowDown/`. Mapped items are served through `<documentStorageURL>/FlowDown/.fp-mirror/`
/// using coordinated I/O against the active data area (`iCloud` or `LocalData`) and `Models.Local/`.
final class FileProviderExtension: NSFileProviderExtension {
    private let store: MappedFileProviderStore
    private let operationQueue = DispatchQueue(label: "wiki.qaq.flowdown.fileprovider.ops", qos: .userInitiated, attributes: .concurrent)

    override init() {
        let storage = NSFileProviderManager.default.documentStorageURL
        let root = storage.appendingPathComponent(SharedFiles.domainPath, isDirectory: true)
        _ = try? SharedFiles.prepareFolder(at: root)
        store = MappedFileProviderStore(config: .live(sharedFolderURL: root))
        super.init()
        _ = Self.removesInterruptedImports
    }

    /// Once per process: another instance may be importing already.
    private static let removesInterruptedImports: Void = {
        let left = MappedFileProviderStore.interruptedImports()
        if !left.isEmpty { DispatchQueue.global(qos: .utility).async { left.forEach { try? FileManager.default.removeItem(at: $0) } } }
    }()

    private var manager: NSFileProviderManager {
        domain.flatMap { NSFileProviderManager(for: $0) } ?? .default
    }

    // MARK: Items and URLs

    override func item(for identifier: NSFileProviderItemIdentifier) throws -> NSFileProviderItem {
        do {
            return try Self.item(store.entry(for: identifier), store: store)
        } catch let error as MappedFileProviderError {
            // There, but it cannot be shown now. Told apart from an item that is gone, which Files drops.
            throw Self.mapError(error, item: identifier, store: store)
        } catch {
            throw NSError.fileProviderErrorForNonExistentItem(withIdentifier: identifier)
        }
    }

    override func urlForItem(withPersistentIdentifier identifier: NSFileProviderItemIdentifier) -> URL? {
        let url = store.urlForItem(withPersistentIdentifier: identifier)
        if let url { store.holdPlace(of: identifier, at: url) }
        return url
    }

    override func persistentIdentifierForItem(at url: URL) -> NSFileProviderItemIdentifier? {
        store.persistentIdentifierForItem(at: url)
    }

    override func providePlaceholder(at url: URL, completionHandler: @escaping @Sendable ((any Error)?) -> Void) {
        let store = store
        operationQueue.async {
            guard let identifier = store.persistentIdentifierForItem(at: url) else {
                completionHandler(NSFileProviderError(.noSuchItem))
                return
            }
            do {
                let entry = try store.entry(for: identifier)
                let item = Self.item(entry, store: store)
                try store.preparePlaceholderDirectory(at: url, identifier: identifier)
                let placeholderURL = NSFileProviderManager.placeholderURL(for: url)
                try FileManager.default.createDirectory(at: placeholderURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try NSFileProviderManager.writePlaceholder(at: placeholderURL, withMetadata: item)
                completionHandler(nil)
            } catch {
                completionHandler(Self.mapError(error, item: identifier, store: store))
            }
        }
    }

    override func startProvidingItem(at url: URL, completionHandler: @escaping @Sendable ((any Error)?) -> Void) {
        let store = store
        operationQueue.async {
            do {
                try store.startProvidingItem(at: url)
                completionHandler(nil)
            } catch {
                completionHandler(Self.mapError(error, item: nil, store: store))
            }
        }
    }

    /// Removes only cached mirror copies inside `.fp-mirror/`; real user files and data areas are never touched.
    override func stopProvidingItem(at url: URL) {
        store.stopProvidingItem(at: url)
    }

    /// Another app saved changes to a file in place: merge/write back mapped items and refresh Files.
    override func itemChanged(at url: URL) {
        let store = store
        let manager = manager
        operationQueue.async {
            Self.signalChanges(in: store.saveChange(at: url), manager: manager)
        }
    }

    // MARK: Enumeration

    override func enumerator(for containerItemIdentifier: NSFileProviderItemIdentifier) throws -> NSFileProviderEnumerator {
        if containerItemIdentifier == .workingSet {
            return FileProviderEnumerator(scope: .workingSet, store: store)
        }
        guard let isContainer = try? store.isContainer(containerItemIdentifier) else {
            throw NSError.fileProviderErrorForNonExistentItem(withIdentifier: containerItemIdentifier)
        }
        let manager = manager
        return FileProviderEnumerator(
            scope: isContainer ? .container(containerItemIdentifier) : .document(containerItemIdentifier),
            store: store,
            onChange: { manager.signalEnumerator(for: containerItemIdentifier) { _ in } },
        )
    }

    // MARK: Actions

    override func importDocument(
        at fileURL: URL,
        toParentItemIdentifier parentItemIdentifier: NSFileProviderItemIdentifier,
        completionHandler: @escaping @Sendable (NSFileProviderItem?, (any Error)?) -> Void,
    ) {
        let store = store
        let manager = manager
        operationQueue.async {
            do {
                let result = try store.importDocument(at: fileURL, toParentItemIdentifier: parentItemIdentifier)
                completionHandler(Self.item(result.entry, store: store), nil)
                Self.signalChanges(in: result.changedContainers, manager: manager)
            } catch {
                completionHandler(nil, Self.mapError(error, item: nil, store: store))
            }
        }
    }

    override func createDirectory(
        withName directoryName: String,
        inParentItemIdentifier parentItemIdentifier: NSFileProviderItemIdentifier,
        completionHandler: @escaping @Sendable (NSFileProviderItem?, (any Error)?) -> Void,
    ) {
        let store = store
        let manager = manager
        operationQueue.async {
            do {
                let result = try store.createDirectory(withName: directoryName, inParentItemIdentifier: parentItemIdentifier)
                completionHandler(Self.item(result.entry, store: store), nil)
                Self.signalChanges(in: result.changedContainers, manager: manager)
            } catch {
                completionHandler(nil, Self.mapError(error, item: nil, store: store))
            }
        }
    }

    override func renameItem(
        withIdentifier itemIdentifier: NSFileProviderItemIdentifier,
        toName itemName: String,
        completionHandler: @escaping @Sendable (NSFileProviderItem?, (any Error)?) -> Void,
    ) {
        let store = store
        let manager = manager
        operationQueue.async {
            do {
                let result = try store.renameItem(withIdentifier: itemIdentifier, toName: itemName)
                completionHandler(Self.item(result.entry, store: store), nil)
                Self.signalChanges(in: result.changedContainers, manager: manager)
            } catch {
                completionHandler(nil, Self.mapError(error, item: itemIdentifier, store: store))
            }
        }
    }

    override func reparentItem(
        withIdentifier itemIdentifier: NSFileProviderItemIdentifier,
        toParentItemWithIdentifier parentItemIdentifier: NSFileProviderItemIdentifier,
        newName: String?,
        completionHandler: @escaping @Sendable (NSFileProviderItem?, (any Error)?) -> Void,
    ) {
        let store = store
        let manager = manager
        operationQueue.async {
            do {
                let result = try store.reparentItem(
                    withIdentifier: itemIdentifier,
                    toParentItemWithIdentifier: parentItemIdentifier,
                    newName: newName,
                )
                completionHandler(Self.item(result.entry, store: store), nil)
                Self.signalChanges(in: result.changedContainers, manager: manager)
            } catch {
                completionHandler(nil, Self.mapError(error, item: itemIdentifier, store: store))
            }
        }
    }

    override func deleteItem(withIdentifier itemIdentifier: NSFileProviderItemIdentifier, completionHandler: @escaping @Sendable ((any Error)?) -> Void) {
        let store = store
        let manager = manager
        operationQueue.async {
            do {
                let changed = try store.deleteItem(withIdentifier: itemIdentifier)
                completionHandler(nil)
                Self.signalChanges(in: changed, manager: manager)
            } catch {
                completionHandler(Self.mapError(error, item: itemIdentifier, store: store))
            }
        }
    }

    override func trashItem(
        withIdentifier itemIdentifier: NSFileProviderItemIdentifier,
        completionHandler: @escaping @Sendable (NSFileProviderItem?, (any Error)?) -> Void,
    ) {
        let store = store
        let manager = manager
        operationQueue.async {
            do {
                let result = try store.trashItem(withIdentifier: itemIdentifier)
                let item = result.entry.map { Self.item($0, store: store) }
                completionHandler(item, nil)
                Self.signalChanges(in: result.changedContainers, manager: manager)
            } catch {
                completionHandler(nil, Self.mapError(error, item: itemIdentifier, store: store))
            }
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
        let store = store
        operationQueue.async {
            do {
                let entry = try store.entry(for: identifier)
                completionHandler(Self.item(entry, store: store), nil)
            } catch {
                completionHandler(nil, Self.mapError(error, item: identifier, store: store))
            }
        }
    }

    private static func item(_ entry: MappedFileProviderEntry, store: MappedFileProviderStore) -> FileProviderItem {
        FileProviderItem.make(entry: entry, rootName: store.text().productName)
    }

    private static func mapError(
        _ error: Error,
        item: NSFileProviderItemIdentifier?,
        store: MappedFileProviderStore,
    ) -> Error {
        switch error {
        case let SharedFilesError.collision(existing):
            let existingID = SharedFilesIdentifiers.itemIdentifier(for: existing)
            if let existingEntry = try? store.entry(for: existingID) {
                return NSError.fileProviderErrorForCollision(with: Self.item(existingEntry, store: store))
            }
            return NSFileProviderError(.filenameCollision)
        case let SharedFilesError.noSuchItem(identifier):
            return NSError.fileProviderErrorForNonExistentItem(withIdentifier: item ?? NSFileProviderItemIdentifier(identifier))
        case SharedFilesError.notADirectory:
            return NSFileProviderError(.noSuchItem)
        case SharedFilesError.invalidName, SharedFilesError.invalidDestination:
            return CocoaError(.fileWriteInvalidFileName)
        case MappedFileProviderError.protectedItem:
            return CocoaError(.fileWriteNoPermission)
        case MappedFileProviderError.unsupportedOperation:
            return NSFileProviderError(.cannotSynchronize)
        case MappedFileProviderError.invalidDocument:
            return CocoaError(.fileReadCorruptFile)
        default:
            return FileProviderEnumerator.fileProviderError(error, store: store)
        }
    }

    private static func signalChanges(in identifiers: [NSFileProviderItemIdentifier], manager: NSFileProviderManager) {
        var signaled = Set(identifiers)
        for identifier in identifiers {
            switch MappedItemID.parse(identifier) {
            case let .conversationPackage(path):
                signaled.insert(MappedItemID.conversationFolder(path).itemIdentifier)
            case let .conversationUserFile(package, _):
                signaled.insert(MappedItemID.conversationFolder(package).itemIdentifier)
                signaled.insert(MappedItemID.conversationPackage(package).itemIdentifier)
            default:
                break
            }
        }
        for identifier in signaled {
            manager.signalEnumerator(for: identifier) { _ in }
        }
        manager.signalEnumerator(for: .workingSet) { _ in }
    }
}
