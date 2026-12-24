#if !targetEnvironment(macCatalyst)

    import FileProvider
    @preconcurrency @testable import FlowDown
    import Foundation
    import os
    @testable import Storage
    import Testing

    /// How often Files has a folder listed, and that an answer without listing says what listing would.
    @Suite(.serialized)
    struct FilesListingTests {
        typealias F = DataAreaFixtures

        private static let day = "2025-12/2025-12-22"
        private static let dayId = NSFileProviderItemIdentifier("convdir:\(day)")
        private static let conversations = MappedRootKind.conversations.itemIdentifier
        private static let dayMs: Int64 = 1_766_400_000_000

        enum Kind: CaseIterable, Sendable { case copy, local }

        private final class Fixture {
            let temporary: URL
            let area: URL
            let store: MappedFileProviderStore
            /// The folders that were listed, by path.
            let listed = OSAllocatedUnfairLock<[String]>(initialState: [])
            /// The names of the folders that cannot be listed.
            let refused = OSAllocatedUnfairLock<Set<String>>(initialState: [])
            let clock = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_766_400_000))
            private var stores: [MappedFileProviderStore] = []
            private let config: MappedFileProviderConfig
            private let kind: Kind

            init(_ kind: Kind) throws {
                self.kind = kind
                temporary = FileManager.default.temporaryDirectory.appendingPathComponent("FilesListing-\(UUID().uuidString)", isDirectory: true)
                let group = temporary.appendingPathComponent("AppGroup", isDirectory: true)
                let shared = SharedFiles.folderURL(containerURL: group)
                let localData = FileProviderBridgeContract.sharedLocalDataURL(containerURL: group)
                area = kind == .copy ? FilesCopy.rootURL(containerURL: group) : localData
                let paths = listed, names = refused, time = clock
                var config = MappedFileProviderConfig(
                    sharedFolderURL: shared,
                    mirrorRootURL: SharedFiles.mirrorURL(folderURL: shared),
                    localDataURL: localData,
                    localModelsURL: FileProviderBridgeContract.sharedLocalModelsURL(containerURL: group),
                    bridgeStateURL: FileProviderBridgeContract.stateDirectoryURL(containerURL: group),
                    copyURL: FilesCopy.rootURL(containerURL: group),
                    requests: FilesRequestStore(containerURL: group),
                    darwinNotificationName: MappedFileProviderContract.darwinDidChangeNotification,
                    onDarwinNotify: {},
                    now: { time.withLock { $0 } },
                    localizationProvider: { "en" },
                )
                config.listFolder = { url in
                    paths.withLock { $0.append(url.path) }
                    if names.withLock({ $0.contains(url.lastPathComponent) }) { throw CocoaError(.fileReadNoPermission) }
                    return try DataAreaItems.contents(of: url)
                }
                self.config = config
                store = MappedFileProviderStore(config: config)
                stores = [store]
                _ = try SharedFiles.prepareFolder(at: shared)
                for folder in [config.bridgeStateURL, area.appendingPathComponent("Conversations"), area.appendingPathComponent("Models"), area.appendingPathComponent("Deleted")] {
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                }
                if kind == .copy { try FilesCopyState(areaId: "area-1", isComplete: true).write(root: area) }
                let record = ActiveAreaBridgeRecord(
                    kind: kind == .copy ? "icloud" : "local", isDebug: false, iCloudFolderName: "FlowDown", updatedAtMs: FilesListingTests.dayMs,
                    areaId: kind == .copy ? "area-1" : nil,
                )
                try JSONEncoder().encode(record).write(to: config.activeAreaFileURL, options: .atomic)
            }

            func cleanup() {
                for store in stores { store.unregisterLocalStateRegistrations() }
                try? FileManager.default.removeItem(at: temporary)
            }

            /// A conversation of the day, named after `number`.
            @discardableResult
            func add(_ number: Int, title: String) throws -> (id: NSFileProviderItemIdentifier, path: String, url: URL) {
                let root = area.appendingPathComponent("Conversations", isDirectory: true)
                let url = try F.package(id: String(format: "%08x-1111-4111-8111-111111111111", number), entries: [title], root: root, creationMs: FilesListingTests.dayMs + Int64(number) * 1000)
                let path = try #require(FDConvStore.relativePath(ofPackage: url, root: root))
                return (NSFileProviderItemIdentifier("convpkg:\(path)"), path, url)
            }

            func addModel(_ id: String, name: String) throws {
                let model = CloudModelFile(
                    objectId: id, deviceId: "test-device", model_identifier: "gpt-test", model_list_endpoint: "$INFERENCE_ENDPOINT$/../../models",
                    creation: Date(timeIntervalSince1970: 1_700_000_000), modified: Date(timeIntervalSince1970: 1_700_000_000), removed: false,
                    endpoint: "https://api.example.com/v1/chat/completions", token: "", headers: [:], bodyFields: "", capabilities: [.tool],
                    context: .medium_64k, temperature_preference: .inherit, response_format: .chatCompletions, comment: "", name: name,
                    modifiedMs: 1_700_000_000_000, hasSecret: true,
                )
                try model.encode().write(to: area.appendingPathComponent("Models/\(id).fdmodel", isDirectory: false), options: .atomic)
            }

            func writeTitles(_ titles: [String: String], dates: Set<String> = []) throws {
                let entries = titles.map { path, title in
                    var entry = TitleBridgeEntry(id: F.newId(), title: title, creationMs: FilesListingTests.dayMs, modifiedMs: FilesListingTests.dayMs)
                    if dates.contains(path) { entry.isDate = true }
                    return (path, entry)
                }
                let file = TitleBridgeFile(updatedAtMs: FilesListingTests.dayMs, entries: Dictionary(uniqueKeysWithValues: entries))
                try JSONEncoder().encode(file).write(to: config.titlesFileURL, options: .atomic)
            }

            /// What `work` returns, and the folders it had listed.
            func listings<Value>(_ work: () throws -> Value) rethrows -> (value: Value, folders: [String]) {
                listed.withLock { $0 = [] }
                let value = try work()
                return (value, listed.withLock { $0 })
            }

            /// What the address is without anything remembered: from a store that was never asked anything.
            func addressFromTheDisk(_ id: NSFileProviderItemIdentifier) -> URL? {
                let fresh = MappedFileProviderStore(config: config)
                stores.append(fresh)
                return fresh.urlForItem(withPersistentIdentifier: id)
            }

            func expectAddresses(_ ids: [NSFileProviderItemIdentifier], _ when: Comment, sourceLocation: SourceLocation = #_sourceLocation) {
                for id in ids {
                    #expect(store.urlForItem(withPersistentIdentifier: id) == addressFromTheDisk(id), when, sourceLocation: sourceLocation)
                }
            }
        }

        // MARK: Addresses

        @Test(arguments: Kind.allCases)
        func `the addresses of a folder that was listed are told without listing it again`(kind: Kind) throws {
            let f = try Fixture(kind)
            defer { f.cleanup() }
            let same = try [1, 2].map { try f.add($0, title: "Same") }
            let known = try f.add(3, title: "Old")
            let unknown = try f.add(4, title: "Only In The File")
            try f.writeTitles([same[0].path: "Same", same[1].path: "Same", known.path: "From FlowDown"])
            for id in ["m1", "m2"] { try f.addModel(id, name: "Same") }

            let names = try Dictionary(uniqueKeysWithValues: (f.store.children(of: Self.dayId) + f.store.children(of: MappedRootKind.cloudModels.itemIdentifier)).map { ($0.itemIdentifier, $0.name) })
            #expect(names[known.id] == "From FlowDown.fdconv" && names[unknown.id] == "Only In The File.fdconv")
            let (addresses, folders) = f.listings { names.keys.reduce(into: [NSFileProviderItemIdentifier: URL]()) { $0[$1] = f.store.urlForItem(withPersistentIdentifier: $1) } }
            #expect(folders.isEmpty)
            #expect(names.count == 10 && Set(addresses.values).count == 10)
            for (id, name) in names {
                #expect(addresses[id]?.lastPathComponent == name)
                #expect(addresses[id] == f.addressFromTheDisk(id))
            }
        }

        @Test(arguments: Kind.allCases)
        func `an address is what listing would say after every change`(kind: Kind) throws {
            let f = try Fixture(kind)
            defer { f.cleanup() }
            let first = try f.add(1, title: "One"), second = try f.add(2, title: "Two"), third = try f.add(3, title: "Three")
            try f.addModel("m1", name: "Model One")
            try f.addModel("m2", name: "Model Two")
            let models = ["m1", "m2"].map { NSFileProviderItemIdentifier("cmodel:\($0).fdmodel") }
            var ids = [first.id, second.id, third.id] + models
            f.expectAddresses(ids, "nothing listed before")

            func change(_ what: Comment, _ work: () throws -> Void) throws {
                _ = try (f.store.children(of: Self.dayId), f.store.children(of: MappedRootKind.cloudModels.itemIdentifier))
                try work()
                f.expectAddresses(ids, what)
                f.expectAddresses(ids, "\(what), asked again")
            }
            func name(_ id: NSFileProviderItemIdentifier) -> String? { f.store.urlForItem(withPersistentIdentifier: id)?.lastPathComponent }

            // FlowDown writes into the file, which says nothing of its folder.
            try change("a new title in the file") {
                let jsonl = ConversationPackage.jsonlURL(package: first.url)
                try ConversationFileWriter.appending(F.entry("In The File", parent: "One", ms: Self.dayMs + 5000), to: Data(contentsOf: jsonl)).write(to: jsonl)
            }
            #expect(name(first.id) == "In The File.fdconv")
            try change("titles of FlowDown") { try f.writeTitles([first.path: "From FlowDown", second.path: "Two", third.path: "12:30"], dates: [third.path]) }
            #expect(name(first.id) == "From FlowDown.fdconv")
            try change("another title of FlowDown") { try f.writeTitles([first.path: "Newer", second.path: "Two"]) }
            #expect(name(first.id) == "Newer.fdconv")
            try change("a rename in Files") { _ = try f.store.renameItem(withIdentifier: first.id, toName: "In Files.fdconv") }
            #expect(name(first.id) == "In Files.fdconv")
            try change("a rename of a model in Files") { _ = try f.store.renameItem(withIdentifier: models[0], toName: "Model Two.fdmodel") }
            #expect(name(models[0]) != name(models[1]))
            try change("a model FlowDown wrote again") { try f.addModel("m2", name: "Model Three") }
            #expect(name(models[1]) == "Model Three.fdmodel" && name(models[0]) == "Model Two.fdmodel")
            try change("another one with the same title") { try ids.append(f.add(4, title: "Two").id) }
            #expect(name(second.id) != "Two.fdconv" && name(second.id) != name(ids[5]))
            try change("the other one gone") { try FileManager.default.removeItem(at: f.area.appendingPathComponent("Conversations/\(ids[5].rawValue.dropFirst("convpkg:".count))")) }
            #expect(name(second.id) == "Two.fdconv")
            try change("one deleted in Files") { _ = try f.store.deleteItem(withIdentifier: third.id) }
            try change("the marker of a deleted model") { try Data().write(to: f.area.appendingPathComponent("Deleted/m2.fdmodel")) }
            try change("the folder cannot be listed") {
                f.refused.withLock { $0 = ["2025-12-22"] }
                #expect(throws: (any Error).self) { try f.store.children(of: Self.dayId) }
            }
            f.refused.withLock { $0 = [] }
            #expect(name(first.id) == "In Files.fdconv")
        }

        @Test
        func `an address in the copy follows what waits for FlowDown and another account`() throws {
            let f = try Fixture(.copy)
            defer { f.cleanup() }
            let here = try f.add(1, title: "Here")
            let away = try f.add(2, title: "Away")
            try FileManager.default.removeItem(at: away.url)
            try F.placeholder(for: away.url)
            try f.addModel("m1", name: "Model")
            let ids = [here.id, away.id, NSFileProviderItemIdentifier("cmodel:m1.fdmodel")]
            _ = try f.store.children(of: Self.dayId)
            // Nothing in the folder changes: it is only written down.
            _ = try f.store.renameItem(withIdentifier: away.id, toName: "Here.fdconv")
            f.expectAddresses(ids, "a rename of one that is not downloaded")
            #expect(f.store.urlForItem(withPersistentIdentifier: here.id)?.lastPathComponent != "Here.fdconv")
            _ = try f.store.children(of: Self.dayId)
            for request in f.store.config.requests.all() { try f.store.config.requests.remove(request) }
            f.expectAddresses(ids, "FlowDown could not carry it out")
            #expect(f.store.urlForItem(withPersistentIdentifier: here.id)?.lastPathComponent == "Here.fdconv")

            _ = try f.store.children(of: MappedRootKind.cloudModels.itemIdentifier)
            var state = FilesCopyState(areaId: "area-1", isComplete: true)
            state.refusedModels["m1.fdmodel"] = .init(reason: .damaged, name: "Refused")
            try state.write(root: f.area)
            f.expectAddresses(ids, "a model FlowDown does not hand out")
            state.areaId = "area-2"
            try state.write(root: f.area)
            f.expectAddresses(ids, "the copy is of another account")
        }

        // MARK: Shared Listings

        private final class Observer: NSObject, NSFileProviderEnumerationObserver, NSFileProviderChangeObserver {
            /// The fewest a page can have.
            let suggestedPageSize = 50
            var items: [NSFileProviderItem] = []
            var next: NSFileProviderPage?
            var updated: [NSFileProviderItem] = []
            var deleted: [String] = []
            var anchor: Data?
            var error: NSError?

            var names: Set<String> { Set(items.map(\.filename)) }

            func didEnumerate(_ updatedItems: [NSFileProviderItem]) { items += updatedItems }
            func finishEnumerating(upTo nextPage: NSFileProviderPage?) { next = nextPage }
            func didUpdate(_ updatedItems: [NSFileProviderItem]) { updated += updatedItems }
            func didDeleteItems(withIdentifiers identifiers: [NSFileProviderItemIdentifier]) { deleted += identifiers.map(\.rawValue) }
            func finishEnumeratingChanges(upTo anchor: NSFileProviderSyncAnchor, moreComing _: Bool) { self.anchor = anchor.rawValue }
            func finishEnumeratingWithError(_ error: any Error) { self.error = error as NSError }
        }

        private static let firstPage = NSFileProviderPage(NSFileProviderPage.initialPageSortedByName as Data)

        @discardableResult
        private static func items(_ enumerator: FileProviderEnumerator, from page: NSFileProviderPage = firstPage) -> Observer {
            let observer = Observer()
            enumerator.enumerateItems(for: observer, startingAt: page)
            return observer
        }

        private static func changes(_ enumerator: FileProviderEnumerator, from anchor: Data) -> Observer {
            let observer = Observer()
            enumerator.enumerateChanges(for: observer, from: NSFileProviderSyncAnchor(anchor))
            return observer
        }

        /// `during` runs inside the answer.
        @discardableResult
        private static func anchor(_ enumerator: FileProviderEnumerator, during: @escaping () -> Void = {}) -> Data? {
            nonisolated(unsafe) let during = during
            let box = OSAllocatedUnfairLock<Data?>(initialState: nil)
            enumerator.currentSyncAnchor { anchor in
                let data = anchor?.rawValue
                box.withLock { $0 = data }
                during()
            }
            return box.withLock { $0 }
        }

        /// As Files asks: for the items inside the answer to the anchor.
        private static func open(_ enumerator: FileProviderEnumerator, from page: NSFileProviderPage = firstPage) -> (anchor: Data?, items: Observer) {
            var items = Observer()
            let anchor = Self.anchor(enumerator) { items = Self.items(enumerator, from: page) }
            return (anchor, items)
        }

        private static func enumerator(_ scope: FileProviderEnumerator.Scope, _ f: Fixture, onChange: (() -> Void)? = nil) -> FileProviderEnumerator {
            FileProviderEnumerator(scope: scope, store: f.store, snapshotStore: MappedFilesSnapshotStore(), onChange: onChange)
        }

        @Test(arguments: [false, true])
        func `the anchor and the items asked for in its answer come from one listing`(isWorkingSet: Bool) throws {
            let f = try Fixture(.copy)
            defer { f.cleanup() }
            try f.add(1, title: "One")
            let enumerator = Self.enumerator(isWorkingSet ? .workingSet : .container(Self.dayId), f)
            let once = try f.listings { try isWorkingSet ? f.store.workingSet().entries : f.store.children(of: Self.dayId) }.folders
            try #require(!once.isEmpty)

            let opened = f.listings { Self.open(enumerator) }
            #expect(opened.folders == once)
            #expect(opened.value.items.names.contains("One.fdconv"))
            let first = try #require(opened.value.anchor)
            #expect(Self.changes(enumerator, from: first).updated.isEmpty)

            // Used once, and the other way round.
            try f.add(2, title: "Two")
            _ = Self.open(enumerator)
            try f.add(3, title: "Three")
            let again = f.listings { Self.items(enumerator) }
            #expect(again.folders == once)
            #expect(again.value.names.isSuperset(of: ["One.fdconv", "Two.fdconv", "Three.fdconv"]))
            let anchor = f.listings { Self.anchor(enumerator) }
            #expect(anchor.folders.isEmpty)
            let last = try #require(anchor.value)
            #expect(Self.changes(enumerator, from: last).updated.isEmpty)
        }

        @Test
        func `the whole library in three pages is listed at most twice`() throws {
            let f = try Fixture(.copy)
            defer { f.cleanup() }
            for number in 0 ..< 120 { try f.add(number, title: "Chat \(number)") }
            let enumerator = Self.enumerator(.workingSet, f)
            let once = f.listings { f.store.workingSet() }

            var pages: [Observer] = []
            var anchors: Set<Data?> = []
            let folders = f.listings {
                var page: NSFileProviderPage? = Self.firstPage
                while let current = page {
                    let (anchor, items) = Self.open(enumerator, from: current)
                    pages.append(items)
                    anchors.insert(anchor)
                    page = items.next
                }
                anchors.insert(Self.anchor(enumerator))
            }.folders
            #expect(pages.count == 3 && anchors.count == 1)
            #expect(folders.count <= 2 * once.folders.count, "\(folders.count) folders, \(once.folders.count) for the whole library once")
            let given = pages.flatMap(\.items).map(\.itemIdentifier)
            #expect(given.count == Set(given).count)
            #expect(Set(given) == Set(once.value.entries.map(\.itemIdentifier)))
        }

        @Test
        func `what is deleted between two pages is told and nothing else goes missing`() throws {
            let f = try Fixture(.copy)
            defer { f.cleanup() }
            let all = try (0 ..< 120).map { try f.add($0, title: String(format: "Chat %03d", $0)) }
            let enumerator = Self.enumerator(.workingSet, f)
            let first = Self.open(enumerator).items
            try FileManager.default.removeItem(at: all[110].url)
            let page = try #require(first.next)
            let second = Self.open(enumerator, from: page)
            let anchor = try #require(second.anchor), last = try #require(second.items.next)
            let third = Self.items(enumerator, from: last)
            #expect(third.next?.rawValue == nil)
            #expect(Set((first.items + second.items.items + third.items).map(\.itemIdentifier)).isSuperset(of: all.map(\.id)))
            #expect(Self.changes(enumerator, from: anchor).deleted == [all[110].id.rawValue])
        }

        @Test
        func `changes asked for between two pages leave the pages whole and the anchor new`() throws {
            let f = try Fixture(.copy)
            defer { f.cleanup() }
            let all = try (0 ..< 120).map { try f.add($0, title: String(format: "Chat %03d", $0)) }
            let enumerator = Self.enumerator(.workingSet, f)
            let first = Self.open(enumerator)
            let anchor = try #require(first.anchor), page = try #require(first.items.next)
            try FileManager.default.removeItem(at: all[0].url)
            let changes = Self.changes(enumerator, from: anchor)
            #expect(changes.deleted == [all[0].id.rawValue])
            #expect(Self.anchor(enumerator) == changes.anchor)
            let second = Self.items(enumerator, from: page)
            let last = try #require(second.next)
            let third = Self.items(enumerator, from: last)
            #expect(Set((first.items.items + second.items + third.items).map(\.itemIdentifier)).isSuperset(of: all.map(\.id)))
        }

        @Test(arguments: [false, true], [false, true])
        func `one deleted between the items and the changes is told as deleted`(isWorkingSet: Bool, isAnchorFirst: Bool) throws {
            let f = try Fixture(.copy)
            defer { f.cleanup() }
            try f.add(1, title: "Stays")
            let goes = try f.add(2, title: "Goes")
            let enumerator = Self.enumerator(isWorkingSet ? .workingSet : .container(Self.dayId), f)
            let anchor: Data
            if isAnchorFirst {
                let opened = Self.open(enumerator)
                #expect(opened.items.names.contains("Goes.fdconv"))
                anchor = try #require(opened.anchor)
            } else {
                #expect(Self.items(enumerator).names.contains("Goes.fdconv"))
                anchor = try #require(Self.anchor(enumerator))
            }
            // A listing with it is there when the changes are asked for.
            Self.anchor(enumerator)
            try FileManager.default.removeItem(at: goes.url)
            let changes = Self.changes(enumerator, from: anchor)
            #expect(changes.deleted == (isWorkingSet ? [] : ["convfold:\(goes.path)"]) + [goes.id.rawValue])
            let names = Self.items(enumerator).names
            #expect(names.contains("Stays.fdconv") && !names.contains("Goes.fdconv"))
            let told = try #require(changes.anchor)
            let after = Self.changes(enumerator, from: told)
            #expect(after.deleted.isEmpty && after.updated.isEmpty && after.error == nil)
        }

        @Test(arguments: [false, true])
        func `what could not be listed is never told as deleted`(isAnchorFirst: Bool) throws {
            let f = try Fixture(.copy)
            defer { f.cleanup() }
            let goes = try f.add(1, title: "One")
            try f.add(2, title: "Two")
            let enumerator = Self.enumerator(.workingSet, f)
            let whole = try #require(Self.open(enumerator).anchor)
            let once = f.listings { f.store.workingSet() }.folders

            f.refused.withLock { $0 = ["2025-12-22"] }
            let away = Self.changes(enumerator, from: whole)
            #expect(away.deleted.isEmpty && away.error == nil)
            let opened = f.listings { () -> (anchor: Data?, items: Observer) in
                if isAnchorFirst { return Self.open(enumerator) }
                let items = Self.items(enumerator)
                return (Self.anchor(enumerator), items)
            }
            #expect(opened.folders == once)
            #expect(!opened.value.items.names.contains("One.fdconv"))
            let partial = try #require(opened.value.anchor), known = try #require(away.anchor)
            for anchor in [whole, known, partial] {
                let changes = Self.changes(enumerator, from: anchor)
                #expect(changes.deleted.isEmpty && changes.error == nil)
            }

            // It can be listed again, and one is really gone: told, or everything is asked for again.
            f.refused.withLock { $0 = [] }
            try FileManager.default.removeItem(at: goes.url)
            #expect(Self.changes(enumerator, from: known).deleted == [goes.id.rawValue])
            #expect(Self.changes(enumerator, from: partial).error?.code == NSFileProviderError.syncAnchorExpired.rawValue)
        }

        @Test
        func `pages of a library that could not be listed whole say so in the anchor`() throws {
            let f = try Fixture(.copy)
            defer { f.cleanup() }
            for number in 0 ..< 60 { try f.addModel("m\(number)", name: "Model \(number)") }
            try f.add(1, title: "One")
            f.refused.withLock { $0 = ["2025-12-22"] }
            let enumerator = Self.enumerator(.workingSet, f)
            _ = try #require(Self.open(enumerator).items.next)
            f.refused.withLock { $0 = [] }
            // A known anchor would say that the pages have the conversation, which they do not.
            let anchor = try #require(Self.anchor(enumerator))
            #expect(Self.changes(enumerator, from: anchor).error?.code == NSFileProviderError.syncAnchorExpired.rawValue)
        }

        @Test
        func `a new title is told when the items were asked for twice`() throws {
            let f = try Fixture(.copy)
            defer { f.cleanup() }
            let added = try f.add(1, title: "Old")
            let enumerator = Self.enumerator(.container(Self.dayId), f)
            #expect(Self.items(enumerator).names == ["Old.fdconv", "Old"])
            try f.writeTitles([added.path: "New"])
            // What Files shows after this is what it was given here.
            var shown = Self.items(enumerator).names
            let anchor = try #require(Self.anchor(enumerator))
            let updated = Self.changes(enumerator, from: anchor).updated
            if !updated.isEmpty { shown = Set(updated.map(\.filename)) }
            #expect(shown == ["New.fdconv", "New"])
        }

        @Test
        func `a delete is told when the anchor was asked for twice`() throws {
            let f = try Fixture(.copy)
            defer { f.cleanup() }
            try f.add(1, title: "Stays")
            let enumerator = Self.enumerator(.container(Self.dayId), f)
            Self.anchor(enumerator)
            let goes = try f.add(2, title: "Goes")
            let anchor = try #require(Self.anchor(enumerator))
            #expect(Self.items(enumerator).names == ["Stays.fdconv", "Stays", "Goes.fdconv", "Goes"])
            try FileManager.default.removeItem(at: goes.url)
            #expect(Self.changes(enumerator, from: anchor).deleted == ["convfold:\(goes.path)", goes.id.rawValue])
        }

        enum Drop: CaseIterable, Sendable { case age, clockSetBack, invalidate, changes, changeInFiles, error }

        @Test(arguments: Drop.allCases)
        func `a listing is not used later than it may be`(drop: Drop) throws {
            let f = try Fixture(.copy)
            defer { f.cleanup() }
            try f.add(1, title: "One")
            let id = try f.add(2, title: "Two").id
            let enumerator = Self.enumerator(.container(Self.dayId), f)
            if drop == .error { f.refused.withLock { $0 = ["2025-12-22"] } }
            let anchor = Self.anchor(enumerator)
            #expect(drop == .error ? anchor == nil : anchor != nil)
            switch drop {
            case .age: f.clock.withLock { $0 += 2 }
            case .clockSetBack: f.clock.withLock { $0 -= 60 }
            case .invalidate: enumerator.invalidate()
            case .changes: _ = Self.changes(enumerator, from: anchor ?? Data())
            case .changeInFiles: _ = try f.store.renameItem(withIdentifier: id, toName: "Renamed.fdconv")
            case .error: f.refused.withLock { $0 = [] }
            }
            let items = f.listings { Self.items(enumerator) }
            #expect(!items.folders.isEmpty)
            let second = drop == .changeInFiles ? "Renamed" : "Two"
            #expect(items.value.names == ["One.fdconv", "One", "\(second).fdconv", second])
        }

        @Test
        func `a listing is dropped when the folder changes`() async throws {
            let f = try Fixture(.copy)
            defer { f.cleanup() }
            try f.add(1, title: "One")
            let signals = OSAllocatedUnfairLock(initialState: 0)
            let enumerator = Self.enumerator(.container(Self.dayId), f) { signals.withLock { $0 += 1 } }
            defer { enumerator.invalidate() }
            Self.anchor(enumerator)
            try f.add(2, title: "Two")
            #expect(await ModelTest.eventually(deadline: .seconds(30)) { signals.withLock { $0 } > 0 })
            #expect(Self.items(enumerator).names == ["One.fdconv", "One", "Two.fdconv", "Two"])
        }
    }

#endif
