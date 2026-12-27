import Combine
import FileProvider
@preconcurrency @testable import FlowDown
import Foundation
import OrderedCollections
import os
@testable import Storage
import Testing

@Suite(.serialized, .globalAppState)
struct SharedLocalStorageMigrationTests {
    typealias F = DataAreaFixtures
    typealias Sandbox = DataAreaSandbox

    private let fm = FileManager.default

    private func makeTempDir(_ label: String) throws -> URL {
        let dir = fm.temporaryDirectory.appendingPathComponent("fd-shared-storage-\(label)-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeModelFile(id: String, name: String, modifiedMs: Int64) -> CloudModelFile {
        let date = Date(timeIntervalSince1970: TimeInterval(modifiedMs) / 1000)
        return CloudModelFile(
            objectId: id,
            deviceId: "dev",
            model_identifier: "openai/\(name.lowercased())",
            model_list_endpoint: "",
            creation: date,
            modified: date,
            endpoint: "https://api.example.invalid/v1/chat/completions",
            name: name,
            modifiedMs: modifiedMs,
            hasSecret: false,
        )
    }

    // MARK: 1. Bridge Contract Paths & Codable Round-Trips

    @Test
    func `bridge contract paths live under App Group FlowDown outside File Provider Storage`() {
        let container = URL(fileURLWithPath: "/tmp/mock-app-group", isDirectory: true)
        #expect(FileProviderBridgeContract.appGroupIdentifier == "group.wiki.qaq")
        #expect(FileProviderBridgeContract.darwinDidChangeNotificationName == "wiki.qaq.flowdown.fileprovider.didChange")

        let localData = FileProviderBridgeContract.sharedLocalDataURL(containerURL: container)
        let localModels = FileProviderBridgeContract.sharedLocalModelsURL(containerURL: container)
        let stateDir = FileProviderBridgeContract.stateDirectoryURL(containerURL: container)
        let activeArea = FileProviderBridgeContract.activeAreaStateURL(containerURL: container)
        let titles = FileProviderBridgeContract.conversationTitlesURL(containerURL: container)
        let extLocal = FileProviderBridgeContract.extensionLocalStateURL(containerURL: container)

        #expect(localData.path == "/tmp/mock-app-group/FlowDown/LocalData")
        #expect(localModels.path == "/tmp/mock-app-group/FlowDown/Models.Local")
        #expect(stateDir.path == "/tmp/mock-app-group/FlowDown/FileProviderState")
        #expect(activeArea.path == "/tmp/mock-app-group/FlowDown/FileProviderState/active-area.json")
        #expect(titles.path == "/tmp/mock-app-group/FlowDown/FileProviderState/titles.json")
        #expect(extLocal.path == "/tmp/mock-app-group/FlowDown/FileProviderState/local-state")

        for url in [localData, localModels, stateDir, activeArea, titles, extLocal] {
            #expect(!url.path.contains("File Provider Storage"), "user data must stay outside File Provider Storage")
        }

        #if !targetEnvironment(macCatalyst)
            #expect(SharedFilesDomain.mappedContainerIdentifiers == [
                .rootContainer,
                .workingSet,
                NSFileProviderItemIdentifier("__fd_conversations__"),
                NSFileProviderItemIdentifier("__fd_cloud_models__"),
                NSFileProviderItemIdentifier("__fd_subscription_models__"),
                NSFileProviderItemIdentifier("__fd_local_models__"),
            ])
        #endif
    }

    @Test
    func `FileProviderActiveAreaState and FileProviderTitleSnapshot round-trip JSON atomically`() throws {
        let root = try makeTempDir("json-roundtrip")
        defer { try? fm.removeItem(at: root) }

        let areaURL = FileProviderBridgeContract.activeAreaStateURL(containerURL: root)
        #expect(FileProviderActiveAreaState.read(from: areaURL) == nil)

        let active = FileProviderActiveAreaState(
            version: 1,
            kind: .iCloud,
            isDebug: true,
            iCloudFolderName: "FlowDown-Debug",
            updatedAtMs: 1_765_785_999_123,
            language: "zh-Hans",
        )
        try active.write(to: areaURL)
        #expect(FileProviderActiveAreaState.read(from: areaURL) == active)
        let areaRaw = try String(contentsOf: areaURL, encoding: .utf8)
        #expect(areaRaw.contains(#""kind":"icloud""#))
        #expect(areaRaw.contains(#""iCloudFolderName":"FlowDown-Debug""#))
        #expect(areaRaw.contains(#""language":"zh-Hans""#))

        // Written by a version that did not publish the language.
        let old = Data(#"{"version":1,"kind":"local","isDebug":false,"iCloudFolderName":"FlowDown","updatedAtMs":1}"#.utf8)
        try old.write(to: areaURL)
        let oldState = try #require(FileProviderActiveAreaState.read(from: areaURL))
        #expect(oldState.kind == .local && oldState.language == nil)

        let localActive = FileProviderActiveAreaState(
            kind: .local,
            isDebug: false,
            iCloudFolderName: "FlowDown",
            updatedAtMs: 1_765_786_000_000,
        )
        try localActive.write(to: areaURL)
        #expect(FileProviderActiveAreaState.read(from: areaURL) == localActive)
        let localRaw = try String(contentsOf: areaURL, encoding: .utf8)
        #expect(localRaw.contains(#""kind":"local""#))

        let titlesURL = FileProviderBridgeContract.conversationTitlesURL(containerURL: root)
        #expect(FileProviderTitleSnapshot.read(from: titlesURL) == nil)

        let snapshot = FileProviderTitleSnapshot(
            version: 1,
            updatedAtMs: 1_765_786_111_222,
            entries: [
                "2026-12/2026-12-22/08-04-27-a1b2c3d4.fdconv": FileProviderConversationTitleEntry(
                    id: "a1b2c3d4-0000-0000-0000-000000000001",
                    title: "Swift Concurrency Notes",
                    creationMs: 1_765_785_867_123,
                    modifiedMs: 1_765_786_100_000,
                ),
                "2026-12/2026-12-22/09-10-00-b2c3d4e5.fdconv": FileProviderConversationTitleEntry(
                    id: "b2c3d4e5-0000-0000-0000-000000000002",
                    title: "中文标题测试",
                    creationMs: 1_765_786_000_000,
                    modifiedMs: 1_765_786_050_000,
                ),
            ],
        )
        try snapshot.write(to: titlesURL)
        #expect(FileProviderTitleSnapshot.read(from: titlesURL) == snapshot)

        // Corrupt JSON returns nil without throwing.
        try Data("{corrupt".utf8).write(to: titlesURL, options: .atomic)
        #expect(FileProviderTitleSnapshot.read(from: titlesURL) == nil)
    }

    // MARK: 2. Darwin Notification Observer Registration, Delivery & Cleanup

    @Test
    func `FileProviderDarwinNotify delivers notifications and unregisters cleanly on deinit`() async throws {
        let customName = "wiki.qaq.flowdown.fileprovider.test.\(UUID().uuidString)"
        let count = OSAllocatedUnfairLock<Int>(initialState: 0)

        do {
            var observer: FileProviderDarwinNotify.Observer? = FileProviderDarwinNotify.Observer(name: customName) {
                count.withLock { $0 += 1 }
            }
            _ = observer

            FileProviderDarwinNotify.post(name: customName)
            let delivered = await ModelTest.eventually(deadline: .seconds(5)) {
                count.withLock { $0 >= 1 }
            }
            #expect(delivered, "observer must receive posted Darwin notification")

            // Release observer -> deinit must unregister cleanly so subsequent posts are NOT delivered.
            observer = nil
        }

        let afterRelease = count.withLock { $0 }
        FileProviderDarwinNotify.post(name: customName)
        try? await Task.sleep(for: .milliseconds(150))
        #expect(count.withLock { $0 } == afterRelease, "deallocated observer must not receive further notifications")

        // Also verify default notification name post() & Observer(handler:) with explicit invalidate().
        let defaultCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let defaultObserver = FileProviderDarwinNotify.Observer {
            defaultCount.withLock { $0 += 1 }
        }
        FileProviderDarwinNotify.post()
        let defaultDelivered = await ModelTest.eventually(deadline: .seconds(5)) {
            defaultCount.withLock { $0 >= 1 }
        }
        #expect(defaultDelivered)
        defaultObserver.invalidate()
        defaultObserver.invalidate() // idempotent
        let frozen = defaultCount.withLock { $0 }
        FileProviderDarwinNotify.post()
        try? await Task.sleep(for: .milliseconds(150))
        #expect(defaultCount.withLock { $0 } == frozen)
    }

    // MARK: 3. Shared LocalData Lossless Migration & Crash-Resume Idempotency

    @Test
    func `migrateLocalDataIfNeeded moves packages, format, Deleted and Models losslessly and stays in backups`() throws {
        let root = try makeTempDir("localdata-migrate")
        defer { try? fm.removeItem(at: root) }

        let appSupport = root.appendingPathComponent("AppSupport", isDirectory: true)
        let appGroup = root.appendingPathComponent("AppGroup", isDirectory: true)
        let sharedLocalData = FileProviderBridgeContract.sharedLocalDataURL(containerURL: appGroup)
        let dirs = LocalDirectories(applicationSupport: appSupport, sharedLocalData: sharedLocalData)
        #expect(dirs.legacyLocalData.path == dirs.base.appendingPathComponent("LocalData").path)
        #expect(dirs.localData.path == sharedLocalData.path)

        let legacy = dirs.legacyLocalData
        try fm.createDirectory(at: legacy, withIntermediateDirectories: true)
        try Data(#"{"version":1}"#.utf8).write(to: legacy.appendingPathComponent("format.json"))

        let convId = F.newId()
        let legacyPkg = try F.package(
            id: convId,
            entries: ["u1", "a1"],
            attachments: ["att.txt": Data("attachment-payload".utf8)],
            root: legacy.appendingPathComponent("Conversations", isDirectory: true),
            creationMs: F.creationMs,
        )
        let relPath = try #require(FDConvStore.relativePath(ofPackage: legacyPkg, root: legacy.appendingPathComponent("Conversations", isDirectory: true)))

        let deletedId = F.newId()
        let legacyMarker = legacy.appendingPathComponent("Deleted/\(deletedId)")
        try fm.createDirectory(at: legacyMarker.deletingLastPathComponent(), withIntermediateDirectories: true)
        try ConversationDeletion.markerData(deletedAt: 1_765_786_000_000).write(to: legacyMarker)

        let modelId = UUID().uuidString
        let legacyModelURL = legacy.appendingPathComponent("Models/\(modelId).fdmodel")
        try fm.createDirectory(at: legacyModelURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let modelFile = makeModelFile(id: modelId, name: "Migrated Cloud Model", modifiedMs: 5_000)
        try modelFile.encode().write(to: legacyModelURL)

        // Run through `DataAreaSetup.run` (which invokes `SharedLocalStorageMigrator.migrateLocalDataIfNeeded` before opening LocalDataArea).
        let env = DataAreaEnvironment(ubiquityContainer: nil, ubiquityIdentityToken: nil, syncEnabled: false, isDebug: false)
        let setup = try DataAreaSetup.run(environment: env, directories: dirs, versions: FakeVersionProvider(), post: false)
        defer {
            DataAreaRegistry.unregister(setup.area)
            DataAreaRegistry.unregisterLocalState(forConversationsRoot: setup.area.conversationsURL)
            DataAreaRegistry.unregisterLocalState(forConversationsRoot: dirs.legacyConversationsRoot)
            DataAreaRegistry.unregisterIndexDirectory(forConversationsRoot: setup.area.conversationsURL)
        }

        #expect(setup.area.kind == .local)
        #expect(setup.area.rootURL.path == sharedLocalData.path)
        #expect(!F.exists(legacy), "empty legacy LocalData directory should be removed after verification")
        #expect(try Data(contentsOf: setup.area.formatURL) == Data(#"{"version":1}"#.utf8))

        let movedPkg = setup.area.conversationsURL.appendingPathComponent(relPath, isDirectory: true)
        #expect(F.exists(movedPkg))
        let parsed = ConversationFileContents.parse(try Data(contentsOf: ConversationPackage.jsonlURL(package: movedPkg)))
        #expect(parsed.header?.id == convId)
        #expect(Set(parsed.lines.compactMap(\.id)) == ["u1", "a1"])
        #expect(try Data(contentsOf: ConversationPackage.attachmentURL(package: movedPkg, fileName: "att.txt")) == Data("attachment-payload".utf8))
        #expect(F.exists(setup.area.deletedURL.appendingPathComponent(deletedId)))
        #expect(SmallFileStore.loadOne(CloudModelFile.self, id: modelId, in: setup.area)?.name == "Migrated Cloud Model")

        // Never excluded from backups and zero hidden stray files in sharedLocalData!
        #expect(try F.isExcludedFromBackup(sharedLocalData) == false)
        #expect(DataAreaScan.strays(in: sharedLocalData).isEmpty)

        // Idempotent second call is a clean no-op.
        let second = SharedLocalStorageMigrator.migrateLocalDataIfNeeded(from: legacy, to: sharedLocalData)
        #expect(second == SharedLocalStorageMigrator.LocalDataMigrationReport())
    }

    @Test
    func `migrateLocalDataIfNeeded is crash-resumable and never deletes newer data on collision`() throws {
        let root = try makeTempDir("localdata-resume")
        defer { try? fm.removeItem(at: root) }

        let legacy = root.appendingPathComponent("LegacyLocalData", isDirectory: true)
        let shared = root.appendingPathComponent("SharedLocalData", isDirectory: true)
        try fm.createDirectory(at: legacy, withIntermediateDirectories: true)
        try fm.createDirectory(at: shared, withIntermediateDirectories: true)

        // Simulate partial migration / crash recovery where BOTH legacy and shared hold data:
        // 1. format.json: legacy has v1, shared has v1 (keep v1).
        try Data(#"{"version":1}"#.utf8).write(to: legacy.appendingPathComponent("format.json"))
        try Data(#"{"version":1}"#.utf8).write(to: shared.appendingPathComponent("format.json"))

        // 2. Same conversation diverged on both sides -> union-merged losslessly with both records and attachments!
        let sharedConvId = F.newId()
        _ = try F.package(
            id: sharedConvId,
            entries: ["base", "legacy-only"],
            attachments: ["legacy.txt": Data("from-legacy".utf8)],
            root: legacy.appendingPathComponent("Conversations", isDirectory: true),
            creationMs: F.creationMs,
        )
        let destPkg = try F.package(
            id: sharedConvId,
            entries: ["base", "shared-newer"],
            attachments: ["shared.txt": Data("from-shared".utf8)],
            root: shared.appendingPathComponent("Conversations", isDirectory: true),
            creationMs: F.creationMs,
        )

        // 3. Another conversation identical on both sides (interrupted after copy before remove).
        let identicalId = F.newId()
        _ = try F.package(id: identicalId, entries: ["same"], root: legacy.appendingPathComponent("Conversations", isDirectory: true), creationMs: F.creationMs + 2000)
        _ = try F.package(id: identicalId, entries: ["same"], root: shared.appendingPathComponent("Conversations", isDirectory: true), creationMs: F.creationMs + 2000)

        // 4. Small file where destination is NEWER than legacy -> newer destination MUST win!
        let modelAId = UUID().uuidString
        let legacyModelA = legacy.appendingPathComponent("Models/\(modelAId).fdmodel")
        let sharedModelA = shared.appendingPathComponent("Models/\(modelAId).fdmodel")
        try fm.createDirectory(at: legacyModelA.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: sharedModelA.deletingLastPathComponent(), withIntermediateDirectories: true)
        try makeModelFile(id: modelAId, name: "Older Legacy", modifiedMs: 1_000).encode().write(to: legacyModelA)
        try makeModelFile(id: modelAId, name: "Newer Shared", modifiedMs: 9_000).encode().write(to: sharedModelA)

        // 5. Small file where legacy is NEWER than destination -> newer legacy MUST win!
        let modelBId = UUID().uuidString
        let legacyModelB = legacy.appendingPathComponent("Models/\(modelBId).fdmodel")
        let sharedModelB = shared.appendingPathComponent("Models/\(modelBId).fdmodel")
        try makeModelFile(id: modelBId, name: "Newer Legacy", modifiedMs: 12_000).encode().write(to: legacyModelB)
        try makeModelFile(id: modelBId, name: "Older Shared", modifiedMs: 2_000).encode().write(to: sharedModelB)

        // 6. Deletion marker where destination has newer timestamp -> keep newer timestamp!
        let delId = F.newId()
        let legacyDel = legacy.appendingPathComponent("Deleted/\(delId)")
        let sharedDel = shared.appendingPathComponent("Deleted/\(delId)")
        try fm.createDirectory(at: legacyDel.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: sharedDel.deletingLastPathComponent(), withIntermediateDirectories: true)
        try ConversationDeletion.markerData(deletedAt: 5_000).write(to: legacyDel)
        try ConversationDeletion.markerData(deletedAt: 10_000).write(to: sharedDel)

        let report = SharedLocalStorageMigrator.migrateLocalDataIfNeeded(from: legacy, to: shared)
        #expect(report.errors == 0)
        #expect(report.packagesMerged == 1)
        #expect(!F.exists(legacy))

        let merged = ConversationFileContents.parse(try Data(contentsOf: ConversationPackage.jsonlURL(package: destPkg)))
        #expect(Set(merged.lines.compactMap(\.id)) == ["base", "legacy-only", "shared-newer"])
        #expect(try Data(contentsOf: ConversationPackage.attachmentURL(package: destPkg, fileName: "legacy.txt")) == Data("from-legacy".utf8))
        #expect(try Data(contentsOf: ConversationPackage.attachmentURL(package: destPkg, fileName: "shared.txt")) == Data("from-shared".utf8))

        #expect(try CloudModelFile.decode(from: Data(contentsOf: sharedModelA)).name == "Newer Shared")
        #expect(try CloudModelFile.decode(from: Data(contentsOf: sharedModelB)).name == "Newer Legacy")
        #expect(try ConversationDeletion.deletedAt(markerData: Data(contentsOf: sharedDel)) == 10_000)
        #expect(DataAreaScan.strays(in: shared).isEmpty)

        // Second run is a clean idempotent no-op.
        let again = SharedLocalStorageMigrator.migrateLocalDataIfNeeded(from: legacy, to: shared)
        #expect(again == SharedLocalStorageMigrator.LocalDataMigrationReport())
    }

    @Test
    func `migrateLocalDataIfNeeded keeps higher format version when legacy has newer version`() throws {
        let root = try makeTempDir("localdata-format-version")
        defer { try? fm.removeItem(at: root) }

        let legacy = root.appendingPathComponent("Legacy", isDirectory: true)
        let shared = root.appendingPathComponent("Shared", isDirectory: true)
        try fm.createDirectory(at: legacy, withIntermediateDirectories: true)
        try fm.createDirectory(at: shared, withIntermediateDirectories: true)

        try Data(#"{"version":2}"#.utf8).write(to: legacy.appendingPathComponent("format.json"))
        try Data(#"{"version":1}"#.utf8).write(to: shared.appendingPathComponent("format.json"))

        let report = SharedLocalStorageMigrator.migrateLocalDataIfNeeded(from: legacy, to: shared)
        #expect(report.errors == 0)
        #expect(try Data(contentsOf: shared.appendingPathComponent("format.json")) == Data(#"{"version":2}"#.utf8))
        #expect(!F.exists(legacy))
    }

    // MARK: 4. Shared Models.Local Migration & Collision Safety

    @Test
    func `migrateLocalModelsIfNeeded moves folders losslessly and renames on collision without overwriting`() throws {
        let root = try makeTempDir("local-models-migrate")
        defer { try? fm.removeItem(at: root) }

        let legacyDir = root.appendingPathComponent("Documents/Models.Local", isDirectory: true)
        let sharedDir = root.appendingPathComponent("AppGroup/FlowDown/Models.Local", isDirectory: true)
        try fm.createDirectory(at: legacyDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: sharedDir, withIntermediateDirectories: true)

        let modelLegacyOnly = ModelTest.localModel("legacy-only", "mlx-community/legacy-only")
        let modelCollidingLegacy = ModelTest.localModel("colliding-legacy", "mlx-community/colliding-legacy")
        let modelCollidingShared = ModelTest.localModel("colliding-shared", "mlx-community/colliding-shared")

        _ = try ModelTest.writeLocalModel(modelLegacyOnly, into: legacyDir, dirName: "legacy-only", files: ["w.bin": Data("legacy1".utf8)])
        _ = try ModelTest.writeLocalModel(modelCollidingLegacy, into: legacyDir, dirName: "SharedName", files: ["w.bin": Data("from-legacy".utf8)])
        _ = try ModelTest.writeLocalModel(modelCollidingShared, into: sharedDir, dirName: "SharedName", files: ["w.bin": Data("from-shared".utf8)])

        let report = SharedLocalStorageMigrator.migrateLocalModelsIfNeeded(from: legacyDir, to: sharedDir)
        #expect(report.errors == 0)
        #expect(report.foldersMoved == 2)
        #expect(report.foldersRenamedOnCollision == 1)
        #expect(!F.exists(legacyDir), "empty legacy Models.Local directory should be removed")

        let folders = LocalModelFolders(directory: sharedDir)
        let snapshot = folders.refresh()
        #expect(Set(snapshot.models.map(\.id)) == ["legacy-only", "colliding-legacy", "colliding-shared"])
        #expect(snapshot.issues.isEmpty)

        let sharedOriginal = sharedDir.appendingPathComponent("SharedName/content/w.bin")
        let sharedMigrated = sharedDir.appendingPathComponent("SharedName-migrated/content/w.bin")
        #expect(try Data(contentsOf: sharedOriginal) == Data("from-shared".utf8))
        #expect(try Data(contentsOf: sharedMigrated) == Data("from-legacy".utf8))

        // Idempotent second run.
        let second = SharedLocalStorageMigrator.migrateLocalModelsIfNeeded(from: legacyDir, to: sharedDir)
        #expect(second == SharedLocalStorageMigrator.LocalModelsMigrationReport())
    }

    @Test
    func `resolveDefaultLocalModelDir uses App Group excluded from backup on iOS and falls back when nil`() throws {
        let root = try makeTempDir("resolve-models-dir")
        defer { try? fm.removeItem(at: root) }

        let legacyDir = root.appendingPathComponent("Documents/Models.Local", isDirectory: true)
        let appGroup = root.appendingPathComponent("AppGroup", isDirectory: true)
        try fm.createDirectory(at: appGroup, withIntermediateDirectories: true)

        let fallback = ModelManager.resolveDefaultLocalModelDir(legacyDir: legacyDir, appGroupContainerURL: nil)
        #expect(fallback.path == legacyDir.path)

        let resolved = ModelManager.resolveDefaultLocalModelDir(legacyDir: legacyDir, appGroupContainerURL: appGroup)
        #if !targetEnvironment(macCatalyst)
            #expect(resolved.path == FileProviderBridgeContract.sharedLocalModelsURL(containerURL: appGroup).path)
            #expect(try F.isExcludedFromBackup(resolved) == true)
        #else
            #expect(resolved.path == legacyDir.path)
        #endif
    }

    // MARK: 5. LocalModelDir Vnode Watcher & Clean FD Lifecycle

    @Test
    func `local model vnode watcher detects external add, rename, edit and delete and closes descriptors cleanly`() async throws {
        let root = try makeTempDir("local-model-vnode")
        defer { try? fm.removeItem(at: root) }

        let modelDir = root.appendingPathComponent("Models.Local", isDirectory: true)
        let tempDir = root.appendingPathComponent("Models.Local.Temp", isDirectory: true)
        try fm.createDirectory(at: modelDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let notifyName = "wiki.qaq.flowdown.test.models.\(UUID().uuidString)"
        let openBefore = LocalModelDirectoryWatcher.openDescriptorCount

        do {
            var manager: ModelManager? = ModelManager(localModelDir: modelDir, localModelDownloadTempDir: tempDir)
            let activeManager = try #require(manager)
            activeManager.gpuSupportProvider = { true }
            activeManager.startWatchingLocalModelDirectory(debounceInterval: .milliseconds(50), darwinNotificationName: notifyName)

            let opened = await ModelTest.eventually(deadline: .seconds(5)) {
                LocalModelDirectoryWatcher.openDescriptorCount == openBefore + 1
            }
            #expect(opened, "vnode watcher should open exactly one O_EVTONLY descriptor")

            // 1. External ADD -> localModels updates automatically without calling scanLocalModels().
            let modelA = ModelTest.localModel("ext-model-a", "mlx-community/ext-a")
            let folderA = try ModelTest.writeLocalModel(modelA, into: modelDir)
            let added = await ModelTest.eventually(deadline: .seconds(5)) {
                activeManager.localModels.value.map(\.id) == [modelA.id]
            }
            #expect(added, "externally added model folder must appear automatically")

            // 2. External RENAME -> cached folder path updates automatically via vnode watcher!
            let changeTicks = OSAllocatedUnfairLock<Int>(initialState: 0)
            let sub = activeManager.modelChangedPublisher.sink { _ in
                changeTicks.withLock { $0 += 1 }
            }
            defer { sub.cancel() }
            let ticksBeforeRename = changeTicks.withLock { $0 }

            let renamedA = modelDir.appendingPathComponent("Renamed By Files", isDirectory: true)
            try fm.moveItem(at: folderA, to: renamedA)
            let renamed = await ModelTest.eventually(deadline: .seconds(5)) {
                activeManager.localModelFolders.cachedFolder(for: modelA.id)?.lastPathComponent == "Renamed By Files"
                    && changeTicks.withLock { $0 } > ticksBeforeRename
            }
            #expect(renamed, "externally renamed model folder must refresh cached folder and publish change")

            // 3. External EDIT of manifest + Darwin notification -> refreshes localModels automatically!
            var edited = modelA
            edited.context = .medium_64k
            try PropertyListEncoder().encode(edited).write(to: LocalModelFolders.manifestURL(in: renamedA), options: .atomic)
            FileProviderDarwinNotify.post(name: notifyName)
            let updated = await ModelTest.eventually(deadline: .seconds(5)) {
                activeManager.localModels.value.first?.context == .medium_64k
            }
            #expect(updated, "external manifest edit + Darwin notification must refresh localModels")

            // 4. External DELETE -> localModels clears automatically!
            try fm.removeItem(at: renamedA)
            let deleted = await ModelTest.eventually(deadline: .seconds(5)) {
                activeManager.localModels.value.isEmpty
            }
            #expect(deleted, "externally deleted model folder must vanish automatically")

            // 5. Releasing ModelManager closes the file descriptor cleanly on deinit.
            manager = nil
        }

        let closed = await ModelTest.eventually(deadline: .seconds(5)) {
            LocalModelDirectoryWatcher.openDescriptorCount == openBefore
        }
        #expect(closed, "watcher file descriptor must close cleanly on ModelManager deinit")
    }

    @Test @MainActor
    func `a local model watcher stopped right after it starts leaves nothing open and does not crash`() async throws {
        let root = try makeTempDir("local-model-watcher-stop")
        defer { try? fm.removeItem(at: root) }
        let openBefore = LocalModelDirectoryWatcher.openDescriptorCount

        for round in 0 ..< 500 {
            let watcher = LocalModelDirectoryWatcher(
                directory: root,
                darwinNotificationName: "wiki.qaq.flowdown.test.watcher-stop",
                onChange: {},
            )
            watcher.start()
            // Different delays, so some of the stops land while the folder is being opened on the watcher's queue.
            for _ in 0 ..< round { sched_yield() }
            watcher.stop()
        }

        let closed = await ModelTest.eventually(deadline: .seconds(5)) {
            LocalModelDirectoryWatcher.openDescriptorCount == openBefore
        }
        #expect(closed, "every stopped watcher must close its descriptor")
    }

    @Test
    func `a folder added while a local model watcher starts is noticed`() async throws {
        let root = try makeTempDir("local-model-watcher-start")
        defer { try? fm.removeItem(at: root) }
        let openBefore = LocalModelDirectoryWatcher.openDescriptorCount
        let rounds = Set(0 ..< 200)
        let noticed = OSAllocatedUnfairLock<Set<Int>>(initialState: [])
        var watchers: [LocalModelDirectoryWatcher] = []

        for round in rounds.sorted() {
            let directory = root.appendingPathComponent("\(round)", isDirectory: true)
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            let added = directory.appendingPathComponent("Added", isDirectory: true)
            let watcher = LocalModelDirectoryWatcher(
                directory: directory,
                debounceInterval: .milliseconds(10),
                darwinNotificationName: "wiki.qaq.flowdown.test.watcher-start",
                onChange: {
                    if FileManager.default.fileExists(atPath: added.path) { noticed.withLock { _ = $0.insert(round) } }
                },
            )
            watchers.append(watcher)
            watcher.start()
            // Different delays, all short, so the folders are added before the watcher listens or just as it starts to.
            for _ in 0 ..< round % 8 { sched_yield() }
            try fm.createDirectory(at: added, withIntermediateDirectories: false)
        }

        _ = await ModelTest.eventually(deadline: .seconds(5)) { noticed.withLock { $0 } == rounds }
        let missed = rounds.subtracting(noticed.withLock { $0 }).sorted()
        #expect(missed.isEmpty, "added folders not noticed: \(missed)")

        watchers.forEach { $0.stop() }
        let closed = await ModelTest.eventually(deadline: .seconds(5)) {
            LocalModelDirectoryWatcher.openDescriptorCount == openBefore
        }
        #expect(closed, "every stopped watcher must close its descriptor")
    }

    // MARK: 6. Active Area & Title Snapshot Cross-Process Bridge

    @Test @MainActor
    func `FDConvDataArea writes active-area.json and ConversationManager publishes titles.json and reacts to Darwin notify`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        try await Sandbox.withAsync("fp-bridge-e2e") { sandbox in
            let mockAppGroup = sandbox.folder.appendingPathComponent("MockAppGroup", isDirectory: true)
            try fm.createDirectory(at: mockAppGroup, withIntermediateDirectories: true)

            let origRootSource = FDConvSession.packageRootSource
            let origPrepare = ConversationManager.prepareDataAreaAtLaunch
            let origScanner = ConversationManager.makePackageScanner
            let origSync = SyncSettings.isSyncEnabled
            let origAutoCreate = ConversationSelectionView.autoCreatesInitialConversationWhenEmpty
            let notifyName = "wiki.qaq.flowdown.test.conv.\(UUID().uuidString)"

            defer {
                FDConvDataArea.resetForTesting()
                ConversationManager.resetFileProviderBridgeForTesting()
                ConversationManager.prepareDataAreaAtLaunch = origPrepare
                ConversationManager.makePackageScanner = origScanner
                FDConvSession.packageRootSource = origRootSource
                SyncSettings.setSyncEnabled(origSync)
                ConversationSelectionView.autoCreatesInitialConversationWhenEmpty = origAutoCreate
                ChatSelection.shared.select(.none)
                ConversationManager.shared.files.reset()
                ConversationManager.shared.scanAll()
            }

            ChatSelection.shared.select(.none)
            ConversationSelectionView.autoCreatesInitialConversationWhenEmpty = false
            await ConversationManager.shared.files.resetAndStopReconciler()
            FDConvDataArea.resetForTesting()
            FDConvDataArea.directoriesProvider = { sandbox.directories }
            FDConvDataArea.versionProviderFactory = { FakeVersionProvider() }
            FDConvDataArea.fileProviderContainerURLProvider = { mockAppGroup }
            FDConvDataArea.environmentProvider = { sync in
                sandbox.environment(iCloud: sync, syncEnabled: sync, isDebug: true)
            }
            ConversationManager.fileProviderContainerURLProvider = { mockAppGroup }
            ConversationManager.fileProviderTitleDebounceInterval = .milliseconds(50)

            // 1. Opening Local area writes active-area.json with kind = local.
            SyncSettings.setSyncEnabled(false)
            let localResult = try await DataAreaQueue.shared.perform {
                try FDConvDataArea.prepare()
            }
            sandbox.track(localResult.area)
            #if !targetEnvironment(macCatalyst)
                let activeLocal = try #require(
                    FileProviderActiveAreaState.read(from: FileProviderBridgeContract.activeAreaStateURL(containerURL: mockAppGroup)),
                )
                #expect(activeLocal.version == 1)
                #expect(activeLocal.kind == .local)
                #expect(activeLocal.isDebug == true)
                #expect(activeLocal.iCloudFolderName == "FlowDown-Debug")
                #expect(activeLocal.language == Bundle.main.preferredLocalizations.first)
            #endif

            // 2. Switching to iCloud area updates active-area.json with kind = icloud.
            let iCloudResult = try await DataAreaQueue.shared.perform {
                try FDConvDataArea.reopen(
                    environment: sandbox.environment(iCloud: true, syncEnabled: true, isDebug: false),
                    directories: sandbox.directories,
                    post: false,
                )
            }
            sandbox.track(iCloudResult.area)
            #if !targetEnvironment(macCatalyst)
                let activeICloud = try #require(
                    FileProviderActiveAreaState.read(from: FileProviderBridgeContract.activeAreaStateURL(containerURL: mockAppGroup)),
                )
                #expect(activeICloud.kind == .iCloud)
                #expect(activeICloud.isDebug == false)
                #expect(activeICloud.iCloudFolderName == "FlowDown")
            #endif

            // 3. Reopen local area, attach ConversationManager, verify titles.json publication and Darwin notify delta!
            let backLocal = try await DataAreaQueue.shared.perform {
                try FDConvDataArea.reopen(
                    environment: sandbox.environment(iCloud: false, syncEnabled: false, isDebug: false),
                    directories: sandbox.directories,
                    post: false,
                )
            }
            sandbox.track(backLocal.area)

            let convId = F.newId()
            let pkg = try ConversationIndexTests.writeConversation(
                id: convId,
                title: "Initial Bridge Title",
                messages: [("u1", "user", "hi"), ("a1", "assistant", "hello")],
                creationMs: F.creationMs,
                root: backLocal.area.conversationsURL,
            )
            let relPath = try #require(FDConvStore.relativePath(ofPackage: pkg, root: backLocal.area.conversationsURL))

            FDConvSession.packageRootSource = .init(resolve: { backLocal.area.conversationsURL }, state: { .ready(backLocal.area.conversationsURL) })
            ConversationManager.makePackageScanner = { LocalDirectoryPackageScanner(area: $0) }
            await ConversationManager.switchDataArea(to: backLocal.area)
            ConversationManager.shared.reinstallFileProviderDarwinObserverForTesting(name: notifyName)

            let titlesURL = FileProviderBridgeContract.conversationTitlesURL(containerURL: mockAppGroup)
            let publishedInitial = await ModelTest.eventually(deadline: .seconds(5)) {
                FileProviderTitleSnapshot.read(from: titlesURL)?.entries[relPath]?.title == "Initial Bridge Title"
            }
            #expect(publishedInitial, "titles.json should publish initial conversation title off-main")

            // Externally append a new title record into the package and fire Darwin notification (simulating Files edit).
            let jsonl = ConversationPackage.jsonlURL(package: pkg)
            let titleRecord = try #require(ConversationInfo(title: "Renamed In Files App").records(parentId: "a1").first)
            try DataAreaFiles.append(
                ConversationEntry(
                    id: titleRecord.id,
                    parentId: titleRecord.parentId,
                    timestamp: ConversationTimestamp.string(milliseconds: F.creationMs + 10_000),
                    body: titleRecord.body,
                ),
                to: jsonl,
            )
            FileProviderDarwinNotify.post(name: notifyName)

            let updatedSidebar = await ModelTest.eventually(deadline: .seconds(5)) {
                ConversationManager.shared.conversations.value[convId]?.title == "Renamed In Files App"
            }
            #expect(updatedSidebar, "Darwin notification must trigger incremental conversation reconciliation")

            let publishedUpdated = await ModelTest.eventually(deadline: .seconds(5)) {
                FileProviderTitleSnapshot.read(from: titlesURL)?.entries[relPath]?.title == "Renamed In Files App"
            }
            #expect(publishedUpdated, "titles.json should update after incremental delta reconciliation")

            await ConversationManager.shared.files.resetAndStopReconciler()
        }
    }

    private final class SpySmallFileScanner: SmallFileScanner, @unchecked Sendable {
        private let lock = NSLock()
        private var onChange: (@Sendable (Set<SmallFileKind>) -> Void)?
        private var triggered: [Set<SmallFileKind>] = []

        var triggeredKinds: [Set<SmallFileKind>] { lock.withLock { triggered } }

        func start(onChange: @escaping @Sendable (Set<SmallFileKind>) -> Void) {
            lock.withLock { self.onChange = onChange }
        }

        func triggerScan(kinds: Set<SmallFileKind>) {
            let cb = lock.withLock { () -> (@Sendable (Set<SmallFileKind>) -> Void)? in
                triggered.append(kinds)
                return onChange
            }
            cb?(kinds)
        }

        func stop() {
            lock.withLock { onChange = nil }
        }
    }

    @Test @MainActor
    func `SmallFilesCoordinator Darwin notification reloads cloud models incrementally`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        try await Sandbox.withAsync("fp-smallfiles-darwin") { sandbox in
            let setup = try sandbox.setup(sandbox.environment(iCloud: false, syncEnabled: false))
            let area = setup.area
            let backend = FakeKeychainBackend()
            let secretStore = SecretStore(backend: backend)
            let notifyName = "wiki.qaq.flowdown.test.smallfiles.\(UUID().uuidString)"
            let spyScanner = SpySmallFileScanner()

            let origSecrets = ModelManager.shared.secretStore
            let origRoot = FDConvSession.packageRootSource
            defer {
                SmallFilesCoordinator.shared.reinstallFileProviderDarwinObserverForTesting(
                    name: FileProviderBridgeContract.darwinDidChangeNotificationName,
                )
                ModelManager.shared.secretStore = origSecrets
                FDConvSession.packageRootSource = origRoot
            }

            FDConvSession.packageRootSource = .init(resolve: { area.conversationsURL }, state: { .ready(area.conversationsURL) })
            await SmallFilesCoordinator.shared.activate(area: area, secretStore: secretStore, scanner: spyScanner)
            SmallFilesCoordinator.shared.reinstallFileProviderDarwinObserverForTesting(name: notifyName)

            let externalId = UUID().uuidString
            let externalModel = makeModelFile(id: externalId, name: "Added From Files", modifiedMs: 50_000)
            try externalModel.encode().write(to: SmallFileKind.model.fileURL(in: area, id: externalId), options: .atomic)

            FileProviderDarwinNotify.post(name: notifyName)
            let reloaded = await ModelTest.eventually(deadline: .seconds(5)) {
                ModelManager.shared.cloudModels.value.contains { $0.id == externalId && $0.name == "Added From Files" }
            }
            #expect(reloaded, "Darwin notification must reload cloud models incrementally")
            #expect(spyScanner.triggeredKinds.contains([.model, .managedModel]))
            #expect(
                spyScanner.triggeredKinds.allSatisfy { $0 == [.model, .managedModel] },
                "only .model and .managedModel should reload, not MCP/templates",
            )

            await SmallFilesCoordinator.shared.deactivate()
        }
    }

    // MARK: - 6. NSFilePresenter Background Suspend & Foreground Resume

    @Test
    func `DataAreaFilePresenterRegistry unregisters presenters in background and re-registers on foreground`() async throws {
        final class StubPresenter: NSObject, NSFilePresenter, @unchecked Sendable {
            let presentedItemURL: URL?
            let presentedItemOperationQueue = OperationQueue()
            init(url: URL) {
                presentedItemURL = url
                super.init()
            }
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fp-presenter-suspend-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let p1 = StubPresenter(url: tempDir.appendingPathComponent("a.fdconv"))
        let p2 = StubPresenter(url: tempDir.appendingPathComponent("b.fdconv"))
        let p3 = StubPresenter(url: tempDir.appendingPathComponent("c.fdconv"))

        let events = OSAllocatedUnfairLock<[(isAdd: Bool, isMain: Bool)]>(initialState: [])
        let callbackCounts = OSAllocatedUnfairLock<[String: Int]>(initialState: [:])
        let previousHook = DataAreaFilePresenterRegistry.onRegistration
        DataAreaFilePresenterRegistry.onRegistration = { isAdd, isMain in
            events.withLock { $0.append((isAdd, isMain)) }
        }
        defer {
            DataAreaFilePresenterRegistry.remove(p1)
            DataAreaFilePresenterRegistry.remove(p2)
            DataAreaFilePresenterRegistry.remove(p3)
            DataAreaFilePresenterRegistry.resumeForForeground()
            DataAreaFilePresenterRegistry.onRegistration = previousHook
        }

        await DataAreaFilePresenterRegistry.waitForPendingOperationsAsync()
        let baselineRegistered = DataAreaFilePresenterRegistry.registeredCount

        DataAreaFilePresenterRegistry.add(p1) { callbackCounts.withLock { $0["p1", default: 0] += 1 } }
        DataAreaFilePresenterRegistry.add(p2) { callbackCounts.withLock { $0["p2", default: 0] += 1 } }
        await DataAreaFilePresenterRegistry.waitForPendingOperationsAsync()

        let beforeSuspend = events.withLock { $0 }
        #expect(beforeSuspend.filter(\.isAdd).count >= 2)
        #expect(beforeSuspend.allSatisfy { !$0.isMain })
        #expect(DataAreaFilePresenterRegistry.registeredCount == baselineRegistered + 2)

        await withCheckedContinuation { continuation in
            DataAreaFilePresenterRegistry.suspendForBackground {
                continuation.resume()
            }
        }
        #expect(DataAreaFilePresenterRegistry.isSuspendedForBackground)
        #expect(DataAreaFilePresenterRegistry.registeredCount == 0, "all presenters must be unregistered before iOS suspension")
        let afterSuspend = events.withLock { $0 }
        #expect(afterSuspend.filter { !$0.isAdd }.count >= baselineRegistered + 2)

        DataAreaFilePresenterRegistry.add(p3) { callbackCounts.withLock { $0["p3", default: 0] += 1 } }
        DataAreaFilePresenterRegistry.remove(p2)
        await DataAreaFilePresenterRegistry.waitForPendingOperationsAsync()
        #expect(DataAreaFilePresenterRegistry.registeredCount == 0)
        #expect(events.withLock { $0.count } == afterSuspend.count)

        await withCheckedContinuation { continuation in
            DataAreaFilePresenterRegistry.resumeForForeground {
                continuation.resume()
            }
        }
        #expect(!DataAreaFilePresenterRegistry.isSuspendedForBackground)
        #expect(DataAreaFilePresenterRegistry.registeredCount == baselineRegistered + 2)
        let counts = callbackCounts.withLock { $0 }
        #expect(counts["p1"] == 2)
        #expect(counts["p2"] == 1)
        #expect(counts["p3"] == 1)
    }

    @Test
    func `migrateLocalDataIfNeeded merges files directory losslessly when colliding packages merge`() throws {
        let root = try makeTempDir("localdata-files-merge")
        defer { try? fm.removeItem(at: root) }

        let legacy = root.appendingPathComponent("Legacy", isDirectory: true)
        let shared = root.appendingPathComponent("Shared", isDirectory: true)
        try fm.createDirectory(at: legacy, withIntermediateDirectories: true)
        try fm.createDirectory(at: shared, withIntermediateDirectories: true)

        let convId = F.newId()
        let legacyPkg = try F.package(
            id: convId,
            entries: ["base", "legacy-msg"],
            root: legacy.appendingPathComponent("Conversations", isDirectory: true),
            creationMs: F.creationMs,
        )
        let sharedPkg = try F.package(
            id: convId,
            entries: ["base", "shared-msg"],
            root: shared.appendingPathComponent("Conversations", isDirectory: true),
            creationMs: F.creationMs,
        )
        let legacyFiles = ConversationPackage.filesURL(package: legacyPkg)
        let sharedFiles = ConversationPackage.filesURL(package: sharedPkg)
        try fm.createDirectory(at: legacyFiles.appendingPathComponent("sub", isDirectory: true), withIntermediateDirectories: true)
        try fm.createDirectory(at: sharedFiles, withIntermediateDirectories: true)
        try Data("legacy-shared-bytes".utf8).write(to: legacyFiles.appendingPathComponent("notes.txt"))
        try Data("only-in-legacy".utf8).write(to: legacyFiles.appendingPathComponent("sub/data.csv"))
        try Data("shared-bytes".utf8).write(to: sharedFiles.appendingPathComponent("notes.txt"))

        let report = SharedLocalStorageMigrator.migrateLocalDataIfNeeded(from: legacy, to: shared)
        #expect(report.packagesMerged == 1)
        #expect(report.errors == 0)
        #expect(!F.exists(legacyPkg))
        #expect(try Data(contentsOf: sharedFiles.appendingPathComponent("notes.txt")) == Data("shared-bytes".utf8))
        #expect(try Data(contentsOf: sharedFiles.appendingPathComponent("notes (conflict).txt")) == Data("legacy-shared-bytes".utf8))
        #expect(try Data(contentsOf: sharedFiles.appendingPathComponent("sub/data.csv")) == Data("only-in-legacy".utf8))
    }

    @Test
    func `migrateLocalDataIfNeeded does not treat packages as identical when legacy holds an empty subdirectory missing from shared`() throws {
        let root = try makeTempDir("localdata-empty-subdir")
        defer { try? fm.removeItem(at: root) }

        let legacy = root.appendingPathComponent("Legacy", isDirectory: true)
        let shared = root.appendingPathComponent("Shared", isDirectory: true)
        try fm.createDirectory(at: legacy, withIntermediateDirectories: true)
        try fm.createDirectory(at: shared, withIntermediateDirectories: true)

        let convId = F.newId()
        let legacyPkg = try F.package(
            id: convId,
            entries: ["base"],
            root: legacy.appendingPathComponent("Conversations", isDirectory: true),
            creationMs: F.creationMs,
        )
        let sharedPkg = try F.package(
            id: convId,
            entries: ["base"],
            root: shared.appendingPathComponent("Conversations", isDirectory: true),
            creationMs: F.creationMs,
        )
        let legacyEmptySub = ConversationPackage.filesURL(package: legacyPkg).appendingPathComponent("empty-folder", isDirectory: true)
        try fm.createDirectory(at: legacyEmptySub, withIntermediateDirectories: true)

        let report = SharedLocalStorageMigrator.migrateLocalDataIfNeeded(from: legacy, to: shared)
        #expect(report.packagesMerged == 1)
        #expect(report.itemsSkipped == 0)
        #expect(report.errors == 0)
        var isDir: ObjCBool = false
        let migratedEmptySub = ConversationPackage.filesURL(package: sharedPkg).appendingPathComponent("empty-folder", isDirectory: true)
        #expect(fm.fileExists(atPath: migratedEmptySub.path, isDirectory: &isDir) && isDir.boolValue)
    }
}
