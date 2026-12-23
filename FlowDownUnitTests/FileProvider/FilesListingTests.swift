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
            #expect(names.count == 6 && Set(addresses.values).count == 6)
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
    }

#endif
