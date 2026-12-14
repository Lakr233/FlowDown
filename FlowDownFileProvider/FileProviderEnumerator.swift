import Dispatch
import FileProvider
import Foundation

/// Lists a folder of the shared folder, a single document, or the working set (every item), and reports what
/// changed since an anchor.
final class FileProviderEnumerator: NSObject, NSFileProviderEnumerator {
    enum Scope {
        case container(String)
        case document(String)
        case workingSet
    }

    private let scope: Scope
    private let folder: SharedFilesFolder
    private let rootName: String
    private let store: SharedFilesSnapshotStore
    private var watcher: DispatchSourceFileSystemObject?

    init(scope: Scope, folder: SharedFilesFolder, rootName: String, store: SharedFilesSnapshotStore = .shared, onChange: (() -> Void)? = nil) {
        self.scope = scope
        self.folder = folder
        self.rootName = rootName
        self.store = store
        super.init()
        if let onChange { watcher = makeWatcher(onChange: onChange) }
    }

    func invalidate() {
        watcher?.cancel()
        watcher = nil
    }

    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        let entries: [SharedFilesEntry]
        do {
            entries = try currentEntries()
        } catch {
            observer.finishEnumeratingWithError(Self.fileProviderError(error))
            return
        }
        let order: SharedFilesPaging.Order
        var offset = 0
        if let resumed = SharedFilesPaging.decode(page.rawValue) {
            order = resumed.order
            offset = resumed.offset
        } else {
            order = page.rawValue == (NSFileProviderPage.initialPageSortedByDate as Data) ? .date : .name
        }
        let size = min(max(observer.suggestedPageSize ?? 200, 50), 1000)
        let result = SharedFilesPaging.page(entries, order: order, offset: offset, size: size)
        observer.didEnumerate(result.items.map(makeItem))
        observer.finishEnumerating(upTo: result.next.map { NSFileProviderPage($0) })
    }

    func enumerateChanges(for observer: NSFileProviderChangeObserver, from syncAnchor: NSFileProviderSyncAnchor) {
        let current: SharedFilesSnapshot
        let entries: [SharedFilesEntry]
        do {
            entries = try currentEntries()
            current = SharedFilesSnapshot(entries: entries)
        } catch {
            observer.finishEnumeratingWithError(Self.fileProviderError(error))
            return
        }
        let anchor = store.remember(current)
        if syncAnchor.rawValue == anchor {
            observer.finishEnumeratingChanges(upTo: syncAnchor, moreComing: false)
            return
        }
        guard let previous = store.snapshot(for: syncAnchor.rawValue) else {
            // An anchor from before this process started: let the system list everything again.
            observer.finishEnumeratingWithError(NSFileProviderError(.syncAnchorExpired))
            return
        }
        let changes = current.changes(since: previous)
        if !changes.deleted.isEmpty {
            observer.didDeleteItems(withIdentifiers: changes.deleted.map(SharedFilesIdentifiers.itemIdentifier(for:)))
        }
        let updated = Set(changes.updated)
        let items = entries.filter { updated.contains($0.identifier) }.map(makeItem)
        if !items.isEmpty { observer.didUpdate(items) }
        observer.finishEnumeratingChanges(upTo: NSFileProviderSyncAnchor(anchor), moreComing: false)
    }

    func currentSyncAnchor(completionHandler: @escaping @Sendable (NSFileProviderSyncAnchor?) -> Void) {
        guard let entries = try? currentEntries() else {
            completionHandler(nil)
            return
        }
        completionHandler(NSFileProviderSyncAnchor(store.remember(SharedFilesSnapshot(entries: entries))))
    }

    private func currentEntries() throws -> [SharedFilesEntry] {
        switch scope {
        case let .container(identifier): try folder.children(of: identifier)
        case let .document(identifier): (try? folder.entry(for: identifier)).map { [$0] } ?? []
        case .workingSet: folder.allEntries()
        }
    }

    private func makeItem(_ entry: SharedFilesEntry) -> NSFileProviderItem {
        FileProviderItem(entry: entry, rootName: rootName)
    }

    /// Watches the enumerated folder or document so changes made outside Files (by FlowDown itself) reach the
    /// screen while it is open.
    private func makeWatcher(onChange: @escaping () -> Void) -> DispatchSourceFileSystemObject? {
        let identifier: String
        let mask: DispatchSource.FileSystemEvent
        switch scope {
        case let .container(container):
            identifier = container
            mask = [.write, .delete, .rename, .link]
        case let .document(document):
            identifier = document
            mask = [.write, .extend, .attrib, .delete, .rename]
        case .workingSet:
            return nil
        }
        guard let url = folder.url(for: identifier) else { return nil }
        let descriptor = open(url.path, O_EVTONLY)
        guard descriptor >= 0 else { return nil }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: mask, queue: .global(qos: .utility))
        source.setEventHandler(handler: onChange)
        source.setCancelHandler { close(descriptor) }
        source.resume()
        return source
    }

    static func fileProviderError(_ error: Error) -> Error {
        switch error {
        case SharedFilesError.noSuchItem, SharedFilesError.notADirectory: NSFileProviderError(.noSuchItem)
        default: error
        }
    }
}
