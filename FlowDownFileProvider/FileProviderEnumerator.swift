#if !targetEnvironment(macCatalyst)

    import Darwin
    import Dispatch
    import FileProvider
    #if FLOWDOWN_UNIT_TESTS
        @preconcurrency @testable import FlowDown
    #endif
    import Foundation
    import os

    /// Lists a container (shared folder, virtual root, conversation date folder, or local model directory), a single
    /// document, or the working set, and reports incremental changes since a sync anchor.
    final class FileProviderEnumerator: NSObject, NSFileProviderEnumerator {
        enum Scope {
            case container(NSFileProviderItemIdentifier)
            case document(NSFileProviderItemIdentifier)
            case workingSet
        }

        private enum Question { case anchor, items }

        private struct Kept {
            /// For the other one of `currentSyncAnchor` and `enumerateItems`: Files asks for the items inside the answer to the
            /// anchor. The same question asked again lists anew, or the other answer would be newer than what Files was given.
            /// Used once and only at once, and never for `enumerateChanges`, which is where deletes are told.
            var shared: (listing: MappedWorkingSet, askedFor: Question, at: Date, storeChanges: Int)?
            /// Goes up with each drop, so that a listing made meanwhile is not kept.
            var drops = 0
            /// What the pages after the first one are cut from: listing everything again for each would be slow, and could
            /// give an item twice or leave one out.
            var pages: MappedWorkingSet?
            /// While they are handed over, the anchor says what is in them, until Files was told of changes.
            var isAnchorOfPages = false

            mutating func dropShared() {
                shared = nil
                drops += 1
            }
        }

        private let scope: Scope
        private let mappedStore: MappedFileProviderStore
        private let snapshotStore: MappedFilesSnapshotStore
        private let watcherLock = NSLock()
        private var onChange: (() -> Void)?
        private let kept = OSAllocatedUnfairLock(uncheckedState: Kept())
        private struct Watcher {
            let url: URL
            let dev: dev_t
            let ino: ino_t
            let source: DispatchSourceFileSystemObject
        }

        private var watcher: Watcher?

        init(
            scope: Scope,
            store: MappedFileProviderStore,
            snapshotStore: MappedFilesSnapshotStore = .shared,
            onChange: (() -> Void)? = nil,
        ) {
            self.scope = scope
            mappedStore = store
            self.snapshotStore = snapshotStore
            self.onChange = onChange
            super.init()
            updateWatcher()
        }

        func invalidate() {
            kept.withLockUnchecked { $0.dropShared() }
            watcherLock.withLock {
                watcher?.source.cancel()
                watcher = nil
                onChange = nil
            }
        }

        func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
            let listing: MappedWorkingSet
            do {
                let isLater = SharedFilesPaging.decode(page.rawValue) != nil
                listing = try (isLater ? kept.withLockUnchecked { $0.pages } : nil) ?? sharedEntries(for: .items)
            } catch {
                observer.finishEnumeratingWithError(Self.fileProviderError(error, store: mappedStore))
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
            let result = MappedFilesPaging.page(listing.entries, order: order, offset: offset, size: size)
            kept.withLockUnchecked {
                // Once changes were told between the pages, only a new first page makes the anchor theirs again.
                $0.isAnchorOfPages = result.next != nil && (offset == 0 || $0.isAnchorOfPages)
                $0.pages = result.next == nil ? nil : listing
            }
            observer.didEnumerate(makeItems(result.items))
            observer.finishEnumerating(upTo: result.next.map { NSFileProviderPage($0) })
        }

        func enumerateChanges(for observer: NSFileProviderChangeObserver, from syncAnchor: NSFileProviderSyncAnchor) {
            kept.withLockUnchecked {
                $0.dropShared()
                $0.isAnchorOfPages = false
            }
            let listing: MappedWorkingSet
            do {
                listing = try currentEntries()
            } catch {
                observer.finishEnumeratingWithError(Self.fileProviderError(error, store: mappedStore))
                return
            }
            let known = snapshotStore.snapshot(for: syncAnchor.rawValue)
            var current = MappedFilesSnapshot(entries: listing.entries)
            if let known { current = current.keeping(known, inside: listing.unlisted) }
            let anchor = snapshotStore.remember(current)
            if syncAnchor.rawValue == anchor {
                observer.finishEnumeratingChanges(upTo: syncAnchor, moreComing: false)
                return
            }
            guard let known else {
                if listing.unlisted.isEmpty {
                    observer.finishEnumeratingWithError(NSFileProviderError(.syncAnchorExpired))
                } else {
                    // Listing everything again now would drop what cannot be listed, so what can be is reported as
                    // changed. The anchor stays, and expires once everything can be listed.
                    observer.didUpdate(makeItems(listing.entries))
                    observer.finishEnumeratingChanges(upTo: syncAnchor, moreComing: false)
                }
                return
            }
            let changes = current.changes(since: known)
            if !changes.deleted.isEmpty {
                observer.didDeleteItems(withIdentifiers: changes.deleted.map(SharedFilesIdentifiers.itemIdentifier(for:)))
            }
            let updated = Set(changes.updated)
            let items = makeItems(listing.entries.filter { updated.contains($0.identifier) })
            if !items.isEmpty { observer.didUpdate(items) }
            observer.finishEnumeratingChanges(upTo: NSFileProviderSyncAnchor(anchor), moreComing: false)
        }

        func currentSyncAnchor(completionHandler: @escaping @Sendable (NSFileProviderSyncAnchor?) -> Void) {
            let pages = kept.withLockUnchecked { $0.isAnchorOfPages ? $0.pages : nil }
            guard let listing = try? pages ?? sharedEntries(for: .anchor) else {
                completionHandler(nil)
                return
            }
            let snapshot = MappedFilesSnapshot(entries: listing.entries)
            guard listing.unlisted.isEmpty else {
                // Remembered, it would say that what cannot be listed now was never there, and its delete later would be
                // told to nobody. An anchor that is not known expires once everything can be listed (`enumerateChanges`).
                completionHandler(NSFileProviderSyncAnchor(Data("unlisted".utf8) + snapshot.anchor))
                return
            }
            completionHandler(NSFileProviderSyncAnchor(snapshotStore.remember(snapshot)))
        }

        /// What was listed a moment ago for the other call, or what is there now, kept for that.
        private func sharedEntries(for question: Question) throws -> MappedWorkingSet {
            let storeChanges = mappedStore.changeCount
            let (shared, drops) = kept.withLockUnchecked { state in
                defer { state.shared = nil }
                return (state.shared, state.drops)
            }
            if let shared, shared.askedFor != question, shared.storeChanges == storeChanges, (0 ..< 2).contains(mappedStore.config.now().timeIntervalSince(shared.at)) {
                return shared.listing
            }
            let listing = try currentEntries()
            let at = mappedStore.config.now()
            kept.withLockUnchecked { state in
                guard state.drops == drops else { return }
                state.shared = (listing, question, at, storeChanges)
            }
            return listing
        }

        private func currentEntries() throws -> MappedWorkingSet {
            updateWatcher()
            // Listing looks for the data area again, and may find it at another place.
            defer { updateWatcher() }
            switch scope {
            case let .container(identifier):
                return try MappedWorkingSet(entries: mappedStore.children(of: identifier))
            case let .document(identifier):
                do { return try MappedWorkingSet(entries: [mappedStore.entry(for: identifier)]) } catch SharedFilesError.noSuchItem {
                    return MappedWorkingSet()
                }
            case .workingSet:
                return mappedStore.workingSet()
            }
        }

        private func makeItems(_ entries: [MappedFileProviderEntry]) -> [NSFileProviderItem] {
            let rootName = mappedStore.text().productName
            return entries.map { FileProviderItem.make(entry: $0, rootName: rootName) }
        }

        /// Watches the item's place on disk. That place changes when the data area becomes available or goes away.
        private func updateWatcher() {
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
                return
            }
            let url = mappedStore.watchableURL(for: identifier)
            watcherLock.withLock {
                guard let onChange else { return }
                var info = stat()
                let hasIdentity = url.map { stat($0.path, &info) == 0 } ?? false
                if let current = watcher {
                    if let url, hasIdentity, current.url == url, current.dev == info.st_dev, current.ino == info.st_ino {
                        return
                    }
                    if url == nil {
                        current.source.cancel()
                        watcher = nil
                        return
                    }
                    current.source.cancel()
                    watcher = nil
                }
                guard let url, hasIdentity else { return }
                let descriptor = open(url.path, O_EVTONLY)
                guard descriptor >= 0 else { return }
                var fdInfo = stat()
                let dev: dev_t
                let ino: ino_t
                if fstat(descriptor, &fdInfo) == 0 {
                    dev = fdInfo.st_dev
                    ino = fdInfo.st_ino
                } else {
                    dev = info.st_dev
                    ino = info.st_ino
                }
                let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: mask, queue: .global(qos: .utility))
                source.setEventHandler { [weak self, kept] in
                    kept.withLockUnchecked { $0.dropShared() }
                    let events = source.data
                    if events.contains(.delete) || events.contains(.rename), let self {
                        self.watcherLock.withLock {
                            if self.watcher?.source === source {
                                self.watcher?.source.cancel()
                                self.watcher = nil
                            }
                        }
                        self.updateWatcher()
                    }
                    onChange()
                }
                source.setCancelHandler { close(descriptor) }
                source.resume()
                watcher = Watcher(url: url, dev: dev, ino: ino, source: source)
            }
        }

        static func fileProviderError(_ error: Error, store: MappedFileProviderStore) -> Error {
            switch error {
            case SharedFilesError.noSuchItem, SharedFilesError.notADirectory:
                NSFileProviderError(.noSuchItem)
            case MappedFileProviderError.serverUnreachable:
                FilesReason.sentenceError(.serverUnreachable, store.text().notDownloaded)
            case MappedFileProviderError.plaintextSecretsRejected:
                FilesReason.sentenceError(.cannotSynchronize, store.text().modelContainsKey)
            case let MappedFileProviderError.unavailable(reason):
                reason.error(store.text())
            default:
                error
            }
        }
    }

#endif
