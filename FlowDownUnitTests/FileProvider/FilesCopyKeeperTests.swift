#if !targetEnvironment(macCatalyst)
    @testable import FlowDown
    import Foundation
    import os
    @testable import Storage
    import Testing

    /// The copy of the iCloud data area that the app keeps for Files, over a data area in a temporary folder.
    @Suite(.serialized, .globalAppState)
    struct FilesCopyKeeperTests {
        private final class Fixture: @unchecked Sendable {
            let sandbox: DataAreaSandbox
            let area: any DataArea
            let group: URL
            let keeper: FilesCopyKeeper
            let packages = OSAllocatedUnfairLock(initialState: [String: String]())
            let isWhole = OSAllocatedUnfairLock(initialState: true)
            let savedSecrets = ModelManager.shared.secretStore
            var copy: URL { FilesCopy.rootURL(containerURL: group) }
            var requests: FilesRequestStore { FilesRequestStore(containerURL: group) }

            init(_ label: String) throws {
                sandbox = try DataAreaSandbox(label)
                area = try sandbox.setup(sandbox.environment(iCloud: true, syncEnabled: true)).area
                group = sandbox.folder.appendingPathComponent("group", isDirectory: true)
                try FileManager.default.createDirectory(at: group, withIntermediateDirectories: true)
                keeper = FilesCopyKeeper.makeForTesting { [packages, isWhole] _ in
                    FilesCopyKeeper.List(packages: packages.withLock { $0 }, isWhole: isWhole.withLock { $0 })
                }
                ModelManager.shared.secretStore = SecretStore(backend: FakeKeychainBackend())
            }

            func finish() {
                keeper.closeForTesting()
                ModelManager.shared.secretStore = savedSecrets
                sandbox.finish()
            }

            @discardableResult
            func add(_ entries: [String] = ["one"], attachments: [String: Data] = [:], listed: Bool = true) throws -> (path: String, id: String, url: URL) {
                let id = DataAreaFixtures.newId()
                let url = try DataAreaFixtures.package(id: id, entries: entries, attachments: attachments, root: area.conversationsURL)
                let path = try #require(FDConvStore.relativePath(ofPackage: url, root: area.conversationsURL))
                if listed { packages.withLock { $0[path] = id } }
                return (path, id, url)
            }

            func addModel(_ id: String, name: String = "Model", token: String = "") throws -> URL {
                let model = CloudModelFile(
                    objectId: id, deviceId: "d", model_identifier: "m", model_list_endpoint: "", creation: Date(), modified: Date(), removed: false,
                    endpoint: "https://api.example.com/v1/chat/completions", token: token, headers: [:], bodyFields: "", capabilities: [],
                    context: .medium_64k, temperature_preference: .inherit, response_format: .chatCompletions, comment: "", name: name,
                    modifiedMs: 1_766_000_000_000, hasSecret: false,
                )
                let url = area.modelsURL.appendingPathComponent("\(id).fdmodel")
                try FileManager.default.createDirectory(at: area.modelsURL, withIntermediateDirectories: true)
                try model.encode().write(to: url)
                return url
            }

            func open(_ areaId: String? = "area-1") { keeper.open(area: area, areaId: areaId, containerURL: group) }

            func makeWhole() async {
                keeper.changed(everything: true)
                await keeper.drainForTesting()
            }

            func inCopy(_ path: String) -> URL { FilesCopy.conversationsURL(root: copy).appendingPathComponent(path, isDirectory: true) }
            func jsonl(_ package: URL) throws -> Data { try Data(contentsOf: ConversationPackage.jsonlURL(package: package)) }

            /// Every file of the archive with its bytes.
            func archive() throws -> [String: Data] {
                var result: [String: Data] = [:]
                for case let url as URL in FileManager.default.enumerator(at: area.rootURL, includingPropertiesForKeys: nil)! where !url.hasDirectoryPath {
                    result[DataAreaScan.relativePath(of: url, in: area.rootURL)] = try Data(contentsOf: url)
                }
                return result
            }
        }

        private func with(_ label: String, _ body: (Fixture) async throws -> Void) async throws {
            let f = try Fixture(label)
            defer { f.finish() }
            try await body(f)
        }

        @Test
        func `the copy is whole once every item was looked at and holds the same bytes`() async throws {
            try await with("copy-whole") { f in
                let a = try f.add(["a1", "a2"], attachments: ["p.png": Data("p".utf8)])
                let b = try f.add()
                _ = try f.addModel("m1")
                f.open()
                #expect(FilesCopyState.read(root: f.copy) == nil)
                f.isWhole.withLock { $0 = false }
                await f.makeWhole()
                // The app's own list is still being made: more may come.
                #expect(FilesCopyState.read(root: f.copy)?.isComplete == false)
                f.isWhole.withLock { $0 = true }
                await f.makeWhole()

                #expect(FilesCopyState.read(root: f.copy) == FilesCopyState(areaId: "area-1", isComplete: true))
                for item in [a, b] { #expect(try f.jsonl(f.inCopy(item.path)) == f.jsonl(item.url)) }
                #expect(try ConversationPackage.read(package: f.inCopy(a.path)).attachments == ["p.png": Data("p".utf8)])
                #expect(FileManager.default.fileExists(atPath: FilesCopy.modelsURL(root: f.copy).appendingPathComponent("m1.fdmodel").path))
                #expect(try FileManager.default.contentsOfDirectory(atPath: FilesCopy.stagingURL(root: f.copy).path).isEmpty)
            }
        }

        enum Damage: CaseIterable { case everything, onePackage, catalog, state, leftHalfMade }

        @Test(arguments: Damage.allCases)
        func `a missing or damaged copy is made again and never changes the archive`(damage: Damage) async throws {
            try await with("copy-damage") { f in
                let items = try (0 ..< 4).map { try f.add(["e\($0)"], attachments: ["p.png": Data("p".utf8)]) }
                _ = try f.addModel("m1")
                f.open()
                await f.makeWhole()
                let before = try f.archive()

                // While the app does not run.
                f.keeper.closeForTesting()
                switch damage {
                case .everything: try FileManager.default.removeItem(at: f.copy)
                case .onePackage: try FileManager.default.removeItem(at: f.inCopy(items[1].path))
                case .catalog:
                    try Data("{".utf8).write(to: FilesCopy.catalogURL(root: f.copy))
                    try FileManager.default.removeItem(at: f.inCopy(items[1].path))
                case .state: try Data("{".utf8).write(to: FilesCopy.stateURL(root: f.copy))
                case .leftHalfMade:
                    var state = try #require(FilesCopyState.read(root: f.copy))
                    state.isComplete = false
                    try state.write(root: f.copy)
                    try FileManager.default.removeItem(at: f.inCopy(items[2].path))
                    try FileManager.default.createDirectory(at: FilesCopy.stagingURL(root: f.copy).appendingPathComponent("x"), withIntermediateDirectories: true)
                }
                f.open()
                await f.makeWhole()

                #expect(try f.archive() == before)
                #expect(FilesCopyState.read(root: f.copy)?.isComplete == true)
                for item in items { #expect(try f.jsonl(f.inCopy(item.path)) == f.jsonl(item.url)) }
                #expect(f.requests.all().isEmpty)
            }
        }

        @Test
        func `the list of what is copied is not written again for each one that is not`() async throws {
            try await with("copy-catalog") { f in
                for index in 0 ..< 240 {
                    // Newest first: 200 that are here, then 40 that are not.
                    let ms = 1_766_400_000_000 - Int64(index) * 60000, id = DataAreaFixtures.newId()
                    let url = try DataAreaFixtures.package(id: id, entries: ["a"], root: f.area.conversationsURL, creationMs: ms)
                    let path = try #require(FDConvStore.relativePath(ofPackage: url, root: f.area.conversationsURL))
                    f.packages.withLock { $0[path] = id }
                }
                for path in f.packages.withLock({ $0.keys.sorted(by: >) }).dropFirst(200) {
                    let url = f.area.conversationsURL.appendingPathComponent(path)
                    try FileManager.default.removeItem(at: url)
                    _ = try DataAreaFixtures.placeholder(for: url)
                }
                f.open()
                await f.makeWhole()
                // After the 200th and at the end.
                #expect(f.keeper.catalogWritesForTesting == 2)
            }
        }

        @Test
        func `a deletion marker is looked for without coordination`() async throws {
            try await with("copy-marker") { f in
                let item = try f.add()
                f.open()
                await f.makeWhole()
                f.packages.withLock { $0 = [:] }
                let marker = ConversationDeletion.markerURL(root: f.area.conversationsURL, conversationId: item.id)
                try FileManager.default.createDirectory(at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data("{}".utf8).write(to: marker)
                let accesses = OSAllocatedUnfairLock(initialState: 0), saved = DataAreaFiles.threadProbe
                DataAreaFiles.threadProbe = { _ in accesses.withLock { $0 += 1 } }
                defer { DataAreaFiles.threadProbe = saved }
                await f.makeWhole()
                #expect(accesses.withLock { $0 } == 0)
                #expect(!FileManager.default.fileExists(atPath: f.inCopy(item.path).path))
            }
        }

        @Test
        func `everything is looked at less and less often while the copy cannot be written`() async throws {
            try await with("copy-full") { f in
                try f.add()
                f.open()
                await f.makeWhole()
                // The models' folder of the copy is in the way of what is to be written.
                try? FileManager.default.removeItem(at: FilesCopy.modelsURL(root: f.copy))
                try Data().write(to: FilesCopy.modelsURL(root: f.copy))
                _ = try f.addModel("m1")
                for expected in [60.0, 300, 1800, 1800] {
                    await f.makeWhole()
                    let next = try #require(f.keeper.nextLookAtEverythingForTesting).timeIntervalSinceNow
                    #expect(abs(next - expected) < 20)
                }
                try FileManager.default.removeItem(at: FilesCopy.modelsURL(root: f.copy))
                await f.makeWhole()
                #expect(f.keeper.nextLookAtEverythingForTesting == nil)
            }
        }

        @Test
        func `the copy goes while the app runs and comes back`() async throws {
            try await with("copy-gone") { f in
                let item = try f.add()
                f.open()
                await f.makeWhole()
                try FileManager.default.removeItem(at: f.copy)
                await f.makeWhole()
                #expect(FilesCopyState.read(root: f.copy)?.isComplete == true)
                #expect(try f.jsonl(f.inCopy(item.path)) == f.jsonl(item.url))
            }
        }

        @Test
        func `only what changed is copied again and what left the list goes`() async throws {
            try await with("copy-change") { f in
                let a = try f.add(["a1"])
                let b = try f.add(["b1"])
                f.open()
                await f.makeWhole()
                func inode(_ path: String) throws -> Int {
                    try #require(FileManager.default.attributesOfItem(atPath: ConversationPackage.jsonlURL(package: f.inCopy(path)).path)[.systemFileNumber] as? Int)
                }
                let untouched = try inode(b.path)
                let changed = try DataAreaFixtures.jsonl(id: a.id, entries: ["a1", "a2"])
                try changed.write(to: ConversationPackage.jsonlURL(package: a.url))
                f.keeper.changed(conversations: [a.path])
                await f.keeper.drainForTesting()
                #expect(try f.jsonl(f.inCopy(a.path)) == changed)
                #expect(try inode(b.path) == untouched)

                // Left the list with its package still there and no marker: the list may only be behind.
                f.packages.withLock { $0[a.path] = nil }
                f.keeper.changed(conversations: [])
                await f.keeper.drainForTesting()
                #expect(FileManager.default.fileExists(atPath: f.inCopy(a.path).path))
                try FileManager.default.removeItem(at: a.url)
                f.keeper.changed(conversations: [])
                await f.keeper.drainForTesting()
                #expect(!FileManager.default.fileExists(atPath: f.inCopy(a.path).path))
                #expect(FileManager.default.fileExists(atPath: f.inCopy(b.path).path))
            }
        }

        @Test
        func `one conversation that cannot be copied is told and does not hold up the rest`() async throws {
            try await with("copy-unreadable") { f in
                let good = try f.add()
                let bad = try f.add()
                let file = ConversationPackage.jsonlURL(package: bad.url).path
                try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file)
                defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file) }
                f.open()
                await f.makeWhole()

                var state = try #require(FilesCopyState.read(root: f.copy))
                #expect(state.isComplete)
                #expect(state.unreadableConversations == [bad.path: .init(errorDomain: NSPOSIXErrorDomain, errorCode: Int(EACCES))])
                #expect(FileManager.default.fileExists(atPath: FilesCopy.placeholderURL(for: f.inCopy(bad.path)).path))
                #expect(FileManager.default.fileExists(atPath: f.inCopy(good.path).path))

                try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file)
                await f.makeWhole()
                state = try #require(FilesCopyState.read(root: f.copy))
                #expect(state.unreadableConversations.isEmpty)
                #expect(try f.jsonl(f.inCopy(bad.path)) == f.jsonl(bad.url))
            }
        }

        @Test
        func `what is not downloaded is shown as such and copied once it is here`() async throws {
            try await with("copy-download") { f in
                let item = try f.add(attachments: ["here.png": Data("h".utf8), "away.png": Data("a".utf8)])
                let away = item.url.appendingPathComponent("attachments/away.png")
                try #require(FileManager.default.fileExists(atPath: away.path))
                try FileManager.default.removeItem(at: away)
                try DataAreaFixtures.placeholder(for: away)
                let whole = try f.add()
                let kept = f.sandbox.folder.appendingPathComponent("kept.fdconv")
                try FileManager.default.moveItem(at: whole.url, to: kept)
                try DataAreaFixtures.placeholder(for: whole.url)
                f.open()
                await f.makeWhole()
                #expect(FilesCopyState.read(root: f.copy)?.isComplete == true)
                #expect(try ConversationPackage.read(package: f.inCopy(item.path)).attachments["here.png"] == Data("h".utf8))
                #expect(FileManager.default.fileExists(atPath: FilesCopy.placeholderURL(for: f.inCopy(item.path).appendingPathComponent("attachments/away.png")).path))
                #expect(FileManager.default.fileExists(atPath: FilesCopy.placeholderURL(for: f.inCopy(whole.path)).path))
                #expect(FilesCopyCatalog.read(root: f.copy, areaId: "area-1")?.conversations[item.path]?.state == .incomplete)

                try FileManager.default.removeItem(at: FilesCopy.placeholderURL(for: whole.url))
                try FileManager.default.moveItem(at: kept, to: whole.url)
                try FileManager.default.removeItem(at: FilesCopy.placeholderURL(for: away))
                try Data("a".utf8).write(to: away)
                f.keeper.changed(conversations: [item.path, whole.path])
                await f.keeper.drainForTesting()
                #expect(try f.jsonl(f.inCopy(whole.path)) == f.jsonl(whole.url))
                #expect(!FileManager.default.fileExists(atPath: FilesCopy.placeholderURL(for: f.inCopy(whole.path)).path))
                #expect(try ConversationPackage.read(package: f.inCopy(item.path)).attachments.count == 2)
            }
        }

        @Test
        func `copying never takes coordination or runs on the main thread`() async throws {
            try await with("copy-coordination") { f in
                for _ in 0 ..< 5 { try f.add(attachments: ["p.png": Data("p".utf8)]) }
                _ = try f.addModel("m1")
                // A writer that holds the whole archive, as iCloud can for long.
                let held = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
                let root = f.area.rootURL
                DispatchQueue.global().async {
                    var error: NSError?
                    NSFileCoordinator().coordinate(writingItemAt: root, options: .forMerging, error: &error) { _ in
                        held.signal()
                        release.wait()
                    }
                }
                await withCheckedContinuation { done in DispatchQueue.global().async {
                    held.wait()
                    done.resume()
                } }
                defer { release.signal() }
                let accesses = DataAreaNotes<URL>()
                let saved = DataAreaFiles.accessProbe
                DataAreaFiles.accessProbe = { accesses.add($0) }
                defer { DataAreaFiles.accessProbe = saved }
                f.open()
                await f.makeWhole()
                #expect(FilesCopyState.read(root: f.copy)?.isComplete == true)
                #expect(accesses.all.filter { $0.path.hasPrefix(root.path) || $0.path.hasPrefix(f.group.path) }.isEmpty)
            }
        }

        @Test
        func `no key ever gets into the copy`() async throws {
            try await with("copy-key") { f in
                _ = try f.addModel("holds", name: "Holds", token: "canary-key")
                try Data(#"{"objectId":"json","name":"Json","bodyFields":"{\"api_key\":\"canary"}"#.utf8).write(to: f.area.modelsURL.appendingPathComponent("json.fdmodel"))
                try Data("canary <<<".utf8).write(to: f.area.modelsURL.appendingPathComponent("damaged.fdmodel"))
                f.open()
                await f.makeWhole()
                for case let url as URL in FileManager.default.enumerator(at: f.group, includingPropertiesForKeys: nil)! where !url.hasDirectoryPath {
                    #expect(try Data(contentsOf: url).range(of: Data("canary".utf8)) == nil, "\(url.lastPathComponent)")
                }
                let cleaned = try CloudModelFile.decode(from: Data(contentsOf: FilesCopy.modelsURL(root: f.copy).appendingPathComponent("holds.fdmodel")))
                #expect(cleaned.name == "Holds" && cleaned.token.isEmpty)
                let refused = try #require(FilesCopyState.read(root: f.copy)).refusedModels
                #expect(refused["json.fdmodel"]?.reason == .keepsKey && refused["damaged.fdmodel"]?.reason == .damaged)
            }
        }

        @Test
        func `another account never sees the copy and local data has none`() async throws {
            try await with("copy-account") { f in
                let item = try f.add()
                f.open()
                await f.makeWhole()
                f.open("area-2")
                #expect(!FileManager.default.fileExists(atPath: f.copy.path))
                f.packages.withLock { $0 = [:] }
                await f.makeWhole()
                #expect(FilesCopyState.read(root: f.copy)?.areaId == "area-2")
                #expect(!FileManager.default.fileExists(atPath: f.inCopy(item.path).path))
                f.open(nil)
                #expect(!FileManager.default.fileExists(atPath: f.copy.path))
                await f.makeWhole()
                #expect(!FileManager.default.fileExists(atPath: f.copy.path))
            }
        }

        @Test
        func `a copy that cannot be written is not called whole and is tried again`() async throws {
            try await with("copy-unwritable") { f in
                let item = try f.add()
                let parent = f.copy.deletingLastPathComponent()
                try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
                try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: parent.path)
                defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: parent.path) }
                let before = try f.archive()
                f.open()
                await f.makeWhole()
                #expect(FilesCopyState.read(root: f.copy) == nil)
                #expect(try f.archive() == before)
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: parent.path)
                await f.makeWhole()
                #expect(FilesCopyState.read(root: f.copy)?.isComplete == true)
                #expect(try f.jsonl(f.inCopy(item.path)) == f.jsonl(item.url))
            }
        }

        @Test
        func `an item with a change waiting is left as the person sees it`() async throws {
            try await with("copy-waiting") { f in
                let deleted = try f.add(["d"]), edited = try f.add(["e"])
                f.open()
                await f.makeWhole()
                try FileManager.default.removeItem(at: f.inCopy(deleted.path))
                let shown = try DataAreaFixtures.jsonl(id: edited.id, entries: ["e", "in-files"])
                try shown.write(to: ConversationPackage.jsonlURL(package: f.inCopy(edited.path)))
                var added: [FilesRequest] = []
                for (item, action) in [(deleted, FilesRequest.Action.deleteConversation), (edited, .renameConversation)] {
                    try added.append(f.requests.add(FilesRequest(areaId: "area-1", createdMs: 1, action: action, path: item.path, name: "n")))
                }
                try DataAreaFixtures.jsonl(id: edited.id, entries: ["e", "in-app"]).write(to: ConversationPackage.jsonlURL(package: edited.url))
                await f.makeWhole()
                #expect(!FileManager.default.fileExists(atPath: f.inCopy(deleted.path).path))
                #expect(try f.jsonl(f.inCopy(edited.path)) == shown)

                for request in added {
                    f.keeper.refresh(request.path, isModel: false, done: request.id)
                    try f.requests.remove(request)
                }
                for item in [deleted, edited] { #expect(try f.jsonl(f.inCopy(item.path)) == f.jsonl(item.url)) }
            }
        }

        @Test
        func `models that cannot be listed keep the copy from being whole`() async throws {
            try await with("copy-models-locked") { f in
                _ = try f.addModel("m1")
                try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: f.area.modelsURL.path)
                defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: f.area.modelsURL.path) }
                f.open()
                await f.makeWhole()
                #expect(FilesCopyState.read(root: f.copy)?.isComplete == false)
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: f.area.modelsURL.path)
                await f.makeWhole()
                #expect(FilesCopyState.read(root: f.copy)?.isComplete == true)
                let model = FilesCopy.modelsURL(root: f.copy).appendingPathComponent("m1.fdmodel")
                #expect(FileManager.default.fileExists(atPath: model.path))

                // Once whole, it keeps what it has.
                try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: f.area.modelsURL.path)
                await f.makeWhole()
                #expect(FileManager.default.fileExists(atPath: model.path))
            }
        }

        @Test
        func `no folder of models in data that is there means no models`() async throws {
            try await with("copy-no-models") { f in
                let item = try f.add()
                try? FileManager.default.removeItem(at: f.area.modelsURL)
                f.open()
                await f.makeWhole()
                #expect(FilesCopyState.read(root: f.copy)?.isComplete == true)
                #expect(FileManager.default.fileExists(atPath: f.inCopy(item.path).path))

                // The data itself is not there: nothing is known.
                f.keeper.closeForTesting()
                try FileManager.default.removeItem(at: f.copy)
                let away = f.sandbox.folder.appendingPathComponent("away")
                try FileManager.default.moveItem(at: f.area.rootURL, to: away)
                f.packages.withLock { $0 = [:] }
                f.open()
                await f.makeWhole()
                #expect(FilesCopyState.read(root: f.copy)?.isComplete != true)
                try FileManager.default.moveItem(at: away, to: f.area.rootURL)
            }
        }

        @Test
        func `a conversation whose place cannot be looked at is listed with the reason and never taken for gone`() async throws {
            try await with("copy-locked-day") { f in
                let item = try f.add()
                let day = item.url.deletingLastPathComponent().path
                func setMode(_ mode: Int) throws { try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: day) }
                defer { try? setMode(0o755) }
                try setMode(0)
                f.open()
                await f.makeWhole()
                let state = try #require(FilesCopyState.read(root: f.copy))
                #expect(state.isComplete && state.unreadableConversations[item.path]?.errorCode == Int(EACCES))
                #expect(FileManager.default.fileExists(atPath: FilesCopy.placeholderURL(for: f.inCopy(item.path)).path))
                try setMode(0o755)
                await f.makeWhole()
                #expect(FileManager.default.fileExists(atPath: f.inCopy(item.path).path))

                try setMode(0)
                f.packages.withLock { $0 = [:] }
                await f.makeWhole()
                #expect(FileManager.default.fileExists(atPath: f.inCopy(item.path).path))
            }
        }

        @Test
        func `what the person changes in Files during a pass is not covered by the older one`() async throws {
            try await with("copy-swap") { f in
                let item = try f.add(["a"])
                f.open()
                await f.makeWhole()
                let shown = try DataAreaFixtures.jsonl(id: item.id, entries: ["a", "in-files"])
                let copied = ConversationPackage.jsonlURL(package: f.inCopy(item.path))
                try DataAreaFixtures.jsonl(id: item.id, entries: ["a", "in-app"]).write(to: ConversationPackage.jsonlURL(package: item.url))
                let requests = f.requests
                f.keeper.setBeforeSwapForTesting { path in
                    _ = try? requests.add(FilesRequest(areaId: "area-1", createdMs: 1, action: .renameConversation, path: path, name: "n"))
                    try? shown.write(to: copied)
                }
                await f.makeWhole()
                f.keeper.setBeforeSwapForTesting(nil)
                #expect(f.requests.all().count == 1)
                #expect(try Data(contentsOf: copied) == shown)
            }
        }

        @Test
        func `files open in other apps go only with another account's data or a wipe`() async throws {
            try await with("copy-open-files") { f in
                let mirror = SharedFiles.mirrorURL(folderURL: SharedFiles.folderURL(containerURL: f.group))
                func openFile() throws { try FileManager.default.createDirectory(at: mirror.appendingPathComponent("conv/x"), withIntermediateDirectories: true) }
                func publish(_ areaId: String?) throws {
                    try FileProviderActiveAreaState(version: 1, kind: areaId == nil ? .local : .iCloud, isDebug: false, iCloudFolderName: "FlowDown", updatedAtMs: 1, language: nil, areaId: areaId)
                        .write(to: FileProviderBridgeContract.activeAreaStateURL(containerURL: f.group))
                }
                try openFile()
                // Updated from a version without ids, sync off and on again, the same account.
                for (before, now) in [(nil, "area-1"), ("area-1", nil), (nil, "area-1"), ("area-1", "area-1")] as [(String?, String?)] {
                    try publish(before)
                    f.open(now)
                    #expect(FileManager.default.fileExists(atPath: mirror.path))
                }
                f.keeper.open(area: f.area, areaId: "area-2", isOtherAccount: true, containerURL: f.group)
                #expect(!FileManager.default.fileExists(atPath: mirror.path))
                try openFile()
                f.keeper.empty(containerURL: f.group)
                #expect(!FileManager.default.fileExists(atPath: mirror.path))
            }
        }

        // MARK: When It Looks

        /// Through the keeper's own timer, which `drainForTesting` goes past.
        private func waitFor(_ url: URL, atMost seconds: TimeInterval = 8) async throws -> Bool {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if FileManager.default.fileExists(atPath: url.path) { return true }
                try await Task.sleep(for: .milliseconds(50))
            }
            return false
        }

        @Test
        func `a change is copied soon while an item that failed waits for its next try`() async throws {
            try await with("copy-timer") { f in
                let bad = try f.add()
                let file = ConversationPackage.jsonlURL(package: bad.url).path
                try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file)
                defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file) }
                f.open()
                f.keeper.changed(everything: true)
                #expect(try await waitFor(FilesCopy.placeholderURL(for: f.inCopy(bad.path))))
                try await Task.sleep(for: .milliseconds(300))
                // The next try is in ten minutes.
                for _ in 0 ..< 2 {
                    let new = try f.add()
                    f.keeper.changed(conversations: [new.path])
                    #expect(try await waitFor(f.inCopy(new.path)))
                    try await Task.sleep(for: .milliseconds(300))
                }
                #expect(FilesCopyState.read(root: f.copy)?.unreadableConversations[bad.path] != nil)
                // Another account does not wait for it either.
                f.open("area-2")
                f.keeper.changed(everything: true)
                #expect(try await waitFor(FilesCopy.placeholderURL(for: f.inCopy(bad.path))))
            }
        }

        @Test
        func `a list that is being made is not looked at again and again`() async throws {
            try await with("copy-partial-list") { f in
                let item = try f.add()
                f.isWhole.withLock { $0 = false }
                f.open()
                f.keeper.changed(everything: true)
                #expect(try await waitFor(f.inCopy(item.path)))
                try await Task.sleep(for: .milliseconds(300))
                let later = try f.add()
                try await Task.sleep(for: .seconds(5))
                #expect(!FileManager.default.fileExists(atPath: f.inCopy(later.path).path))
                #expect(FilesCopyState.read(root: f.copy)?.isComplete == false)
                // The whole list asks for everything.
                f.isWhole.withLock { $0 = true }
                f.keeper.changed(everything: true)
                #expect(try await waitFor(f.inCopy(later.path)))
                await f.keeper.drainForTesting()
                #expect(FilesCopyState.read(root: f.copy)?.isComplete == true)
            }
        }

        // MARK: Made Anew

        @Test
        func `an item with a change waiting comes back when the copy is made anew`() async throws {
            try await with("copy-anew") { f in
                let renamed = try f.add(["r"]), deleted = try f.add(["d"])
                let model = try f.addModel("m1").lastPathComponent
                f.open()
                await f.makeWhole()
                for (path, action) in [(renamed.path, FilesRequest.Action.renameConversation), (deleted.path, .deleteConversation), (model, .renameModel)] {
                    try f.requests.add(FilesRequest(areaId: "area-1", createdMs: 1, action: action, path: path, name: "n"))
                }
                f.open(nil)
                #expect(!FileManager.default.fileExists(atPath: f.copy.path))
                f.open()
                await f.makeWhole()
                #expect(FileManager.default.fileExists(atPath: f.inCopy(renamed.path).path))
                #expect(FileManager.default.fileExists(atPath: FilesCopy.modelsURL(root: f.copy).appendingPathComponent(model).path))
                #expect(!FileManager.default.fileExists(atPath: f.inCopy(deleted.path).path))
            }
        }

        @Test
        func `signing out in the middle of the first copy leaves nothing of it`() async throws {
            try await with("copy-left") { f in
                try f.add()
                let left = OSAllocatedUnfairLock(initialState: false)
                f.keeper.setBeforeSwapForTesting { _ in
                    left.withLock { $0 = true }
                    f.open(nil)
                }
                f.open()
                await f.makeWhole()
                #expect(left.withLock { $0 })
                #expect(!FileManager.default.fileExists(atPath: f.copy.path))
            }
        }

        @Test
        func `what a stopped copy left behind goes when the data is opened`() async throws {
            try await with("copy-staging") { f in
                try f.add()
                f.open()
                await f.makeWhole()
                let left = FilesCopy.stagingURL(root: f.copy).appendingPathComponent("left", isDirectory: true)
                try FileManager.default.createDirectory(at: left, withIntermediateDirectories: true)
                try Data("x".utf8).write(to: left.appendingPathComponent("conversation.jsonl"))
                f.open()
                await f.keeper.drainForTesting()
                #expect(!FileManager.default.fileExists(atPath: left.path))
                #expect(FilesCopyState.read(root: f.copy)?.isComplete == true)
            }
        }

        @Test
        func `nothing is copied while the data is wiped`() async throws {
            try await with("copy-wiping") { f in
                let item = try f.add()
                f.open()
                await f.makeWhole()
                f.keeper.empty(containerURL: f.group)
                await f.makeWhole()
                #expect(!FileManager.default.fileExists(atPath: f.copy.path))
                try FileManager.default.removeItem(at: item.url)
                f.packages.withLock { $0 = [:] }
                f.keeper.resume()
                await f.keeper.drainForTesting()
                #expect(FilesCopyState.read(root: f.copy)?.isComplete == true)
                #expect(!FileManager.default.fileExists(atPath: f.inCopy(item.path).path))
            }
        }

        @Test
        func `subscription models mirror into the copy and credential-tainted or damaged files are refused`() async throws {
            try await with("copy-subscription-models") { f in
                try FileManager.default.createDirectory(at: f.area.managedModelsURL, withIntermediateDirectories: true)
                let clean = ManagedModelFile(
                    objectId: "sub-clean",
                    provider: "chatgpt",
                    account: .init(subject: "sub-1", email: "user@example.com", clientID: "cid"),
                    models: [.init(identifier: "gpt-test", name: "GPT Test", capabilities: [.tool], contextLength: 128_000)],
                    creation: Date(timeIntervalSince1970: 1_766_000_000),
                )
                try clean.encode().write(to: f.area.managedModelsURL.appendingPathComponent("sub-clean.fdmm"))

                var taintedPlist = try #require(
                    PropertyListSerialization.propertyList(from: clean.encode(), format: nil) as? [String: Any],
                )
                taintedPlist["objectId"] = "sub-tainted"
                taintedPlist["access_token"] = "canary-fdmm-token"
                try PropertyListSerialization.data(fromPropertyList: taintedPlist, format: .xml, options: 0)
                    .write(to: f.area.managedModelsURL.appendingPathComponent("sub-tainted.fdmm"))
                try Data("canary-fdmm-broken <<<".utf8)
                    .write(to: f.area.managedModelsURL.appendingPathComponent("sub-damaged.fdmm"))

                f.open()
                await f.makeWhole()

                for case let url as URL in FileManager.default.enumerator(at: f.group, includingPropertiesForKeys: nil)! where !url.hasDirectoryPath {
                    #expect(try Data(contentsOf: url).range(of: Data("canary-fdmm".utf8)) == nil, "\(url.lastPathComponent)")
                }
                let copiedURL = FilesCopy.managedModelsURL(root: f.copy).appendingPathComponent("sub-clean.fdmm")
                #expect(try ManagedModelFile.decode(from: Data(contentsOf: copiedURL)) == clean)
                let refused = try #require(FilesCopyState.read(root: f.copy)).refusedSubscriptionModels
                #expect(refused["sub-tainted.fdmm"]?.reason == .keepsKey)
                #expect(refused["sub-damaged.fdmm"]?.reason == .damaged)

                // Deleting via tombstone removes it from the copy.
                try FileManager.default.createDirectory(at: f.area.deletedURL, withIntermediateDirectories: true)
                try Data().write(to: SmallFileKind.managedModel.markerURL(in: f.area, id: "sub-clean"))
                f.keeper.changed(subscriptionModels: true)
                await f.keeper.drainForTesting()
                #expect(!FileManager.default.fileExists(atPath: copiedURL.path))
            }
        }

        @Test
        func `stamp ofPackage skips symlinks on files root and children including circular directory links`() async throws {
            try await with("copy-stamp-symlinks") { f in
                let item = try f.add()
                let filesDir = ConversationPackage.filesURL(package: item.url)
                let outsideDir = f.sandbox.folder.appendingPathComponent("outside", isDirectory: true)
                try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
                let outsideFile = outsideDir.appendingPathComponent("external.txt")
                try Data("v1".utf8).write(to: outsideFile)

                // 1. Symlinked `files/` root produces the same stamp as a package without `files/`.
                let baselineStamp = FilesCopyKeeper.stamp(ofPackage: item.url)
                try FileManager.default.createSymbolicLink(at: filesDir, withDestinationURL: outsideDir)
                #expect(FilesCopyKeeper.stamp(ofPackage: item.url) == baselineStamp)
                try Data("v2-longer".utf8).write(to: outsideFile)
                #expect(FilesCopyKeeper.stamp(ofPackage: item.url) == baselineStamp)

                // 2. Real `files/` dir with a child file symlink and circular directory symlink ignores both without looping.
                try FileManager.default.removeItem(at: filesDir)
                try FileManager.default.createDirectory(at: filesDir, withIntermediateDirectories: true)
                try Data("real-file".utf8).write(to: filesDir.appendingPathComponent("real.txt"))
                let realOnlyStamp = FilesCopyKeeper.stamp(ofPackage: item.url)

                try FileManager.default.createSymbolicLink(
                    at: filesDir.appendingPathComponent("link.txt"),
                    withDestinationURL: outsideFile,
                )
                try FileManager.default.createSymbolicLink(
                    at: filesDir.appendingPathComponent("loop-dir"),
                    withDestinationURL: filesDir,
                )
                #expect(FilesCopyKeeper.stamp(ofPackage: item.url) == realOnlyStamp)
                try Data("v3-modified-outside".utf8).write(to: outsideFile)
                #expect(FilesCopyKeeper.stamp(ofPackage: item.url) == realOnlyStamp)
            }
        }
    }
#endif
