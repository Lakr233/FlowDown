#if !targetEnvironment(macCatalyst)

    import Darwin
    import Dispatch
    import FileProvider
    #if FLOWDOWN_UNIT_TESTS
        @preconcurrency @testable import FlowDown
    #endif
    import Foundation

    /// Lists a container (shared folder, virtual root, conversation date folder, or local model directory), a single
    /// document, or the working set, and reports incremental changes since a sync anchor.
    final class FileProviderEnumerator: NSObject, NSFileProviderEnumerator {
        enum Scope {
            case container(NSFileProviderItemIdentifier)
            case document(NSFileProviderItemIdentifier)
            case workingSet
        }

        private let scope: Scope
        private let mappedStore: MappedFileProviderStore
        private let rootName: String
        private let snapshotStore: MappedFilesSnapshotStore
        private var watcher: DispatchSourceFileSystemObject?

        init(
            scope: Scope,
            store: MappedFileProviderStore,
            rootName: String,
            snapshotStore: MappedFilesSnapshotStore = .shared,
            onChange: (() -> Void)? = nil,
        ) {
            self.scope = scope
            mappedStore = store
            self.rootName = rootName
            self.snapshotStore = snapshotStore
            super.init()
            if let onChange { watcher = makeWatcher(onChange: onChange) }
        }

        func invalidate() {
            watcher?.cancel()
            watcher = nil
        }

        func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
            let entries: [MappedFileProviderEntry]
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
            let result = MappedFilesPaging.page(entries, order: order, offset: offset, size: size)
            observer.didEnumerate(result.items.map(makeItem))
            observer.finishEnumerating(upTo: result.next.map { NSFileProviderPage($0) })
        }

        func enumerateChanges(for observer: NSFileProviderChangeObserver, from syncAnchor: NSFileProviderSyncAnchor) {
            let current: MappedFilesSnapshot
            let entries: [MappedFileProviderEntry]
            do {
                entries = try currentEntries()
                current = MappedFilesSnapshot(entries: entries)
            } catch {
                observer.finishEnumeratingWithError(Self.fileProviderError(error))
                return
            }
            let anchor = snapshotStore.remember(current)
            if syncAnchor.rawValue == anchor {
                observer.finishEnumeratingChanges(upTo: syncAnchor, moreComing: false)
                return
            }
            guard let previous = snapshotStore.snapshot(for: syncAnchor.rawValue) else {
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
            completionHandler(NSFileProviderSyncAnchor(snapshotStore.remember(MappedFilesSnapshot(entries: entries))))
        }

        private func currentEntries() throws -> [MappedFileProviderEntry] {
            switch scope {
            case let .container(identifier):
                try mappedStore.children(of: identifier)
            case let .document(identifier):
                (try? mappedStore.entry(for: identifier)).map { [$0] } ?? []
            case .workingSet:
                mappedStore.allEntries()
            }
        }

        private func makeItem(_ entry: MappedFileProviderEntry) -> NSFileProviderItem {
            FileProviderItem.make(entry: entry, rootName: rootName)
        }

        private func makeWatcher(onChange: @escaping () -> Void) -> DispatchSourceFileSystemObject? {
            let identifier: NSFileProviderItemIdentifier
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
            guard let url = mappedStore.watchableURL(for: identifier) else { return nil }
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
            case SharedFilesError.noSuchItem, SharedFilesError.notADirectory:
                NSFileProviderError(.noSuchItem)
            case MappedFileProviderError.serverUnreachable:
                NSFileProviderError(.serverUnreachable)
            default:
                error
            }
        }
    }

#endif
