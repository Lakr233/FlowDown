#if !targetEnvironment(macCatalyst)

    import FileProvider
    @preconcurrency @testable import FlowDown
    import Foundation
    import os
    import Storage
    import Testing
    import UniformTypeIdentifiers

    @Suite(.serialized)
    struct MappedFileProviderTests {
        /// The extension's bundle inside the app, where its strings are.
        private static let extensionBundle: Bundle = Bundle.main.builtInPlugInsURL
            .flatMap { Bundle(url: $0.appendingPathComponent("FlowDownFileProvider.appex", isDirectory: true)) } ?? .main

        // MARK: - Test Fixture Harness

        private final class Fixture: @unchecked Sendable {
            let tempRoot: URL
            let groupRoot: URL
            let sharedFolderURL: URL
            let mirrorRootURL: URL
            let localDataURL: URL
            let localModelsURL: URL
            let bridgeStateURL: URL
            /// FlowDown's copy of the data in iCloud.
            let copyURL: URL
            let requests: FilesRequestStore

            let darwinNotifyCount = OSAllocatedUnfairLock(initialState: 0)
            let languageBox = OSAllocatedUnfairLock<String?>(initialState: "en")
            let nowBox = OSAllocatedUnfairLock<Date>(initialState: Date(timeIntervalSince1970: 1_766_400_000)) // 2025-12-22
            /// Makes reading a model file fail, by file name.
            let modelReadErrors = OSAllocatedUnfairLock<[String: NSError]>(initialState: [:])
            /// Makes listing a folder fail, by folder name.
            let folderListErrors = OSAllocatedUnfairLock<[String: NSError]>(initialState: [:])

            var store: MappedFileProviderStore!

            init() throws {
                let fm = FileManager.default
                tempRoot = fm.temporaryDirectory.appendingPathComponent("MappedFPTests-\(UUID().uuidString)", isDirectory: true)
                groupRoot = tempRoot.appendingPathComponent("AppGroup", isDirectory: true)
                sharedFolderURL = SharedFiles.folderURL(containerURL: groupRoot)
                mirrorRootURL = SharedFiles.mirrorURL(folderURL: sharedFolderURL)
                let flowDownDir = groupRoot.appendingPathComponent("FlowDown", isDirectory: true)
                localDataURL = flowDownDir.appendingPathComponent("LocalData", isDirectory: true)
                localModelsURL = flowDownDir.appendingPathComponent("Models.Local", isDirectory: true)
                bridgeStateURL = flowDownDir.appendingPathComponent("FileProviderState", isDirectory: true)
                copyURL = FilesCopy.rootURL(containerURL: groupRoot)
                requests = FilesRequestStore(containerURL: groupRoot)

                _ = try SharedFiles.prepareFolder(at: sharedFolderURL)
                try fm.createDirectory(at: localDataURL, withIntermediateDirectories: true)
                try fm.createDirectory(at: bridgeStateURL, withIntermediateDirectories: true)

                store = makeStore()
            }

            func makeStore() -> MappedFileProviderStore {
                let notifyBox = darwinNotifyCount
                let langBox = languageBox
                let clockBox = nowBox
                let readErrors = modelReadErrors
                let listErrors = folderListErrors

                var config = MappedFileProviderConfig(
                    sharedFolderURL: sharedFolderURL,
                    mirrorRootURL: mirrorRootURL,
                    localDataURL: localDataURL,
                    localModelsURL: localModelsURL,
                    bridgeStateURL: bridgeStateURL,
                    copyURL: copyURL,
                    requests: requests,
                    darwinNotificationName: MappedFileProviderContract.darwinDidChangeNotification,
                    onDarwinNotify: {
                        notifyBox.withLock { $0 += 1 }
                    },
                    now: { clockBox.withLock { $0 } },
                    localizationProvider: { langBox.withLock { $0 } },
                )
                config.textBundle = MappedFileProviderTests.extensionBundle
                config.readModelFile = { url in
                    if let error = readErrors.withLock({ $0[url.lastPathComponent] }) { throw error }
                    return try Data(contentsOf: url)
                }
                config.listFolder = { url in
                    if let error = listErrors.withLock({ $0[url.lastPathComponent] }) { throw error }
                    return try DataAreaItems.contents(of: url)
                }
                return MappedFileProviderStore(config: config)
            }

            func cleanup() {
                store?.unregisterLocalStateRegistrations()
                try? FileManager.default.removeItem(at: tempRoot)
            }

            func writeActiveArea(kind: String, isDebug: Bool = false, iCloudFolderName: String = "FlowDown", language: String? = nil) throws {
                let record = ActiveAreaBridgeRecord(
                    version: 1,
                    kind: kind,
                    isDebug: isDebug,
                    iCloudFolderName: iCloudFolderName,
                    updatedAtMs: ConversationTimestamp.milliseconds(of: nowBox.withLock { $0 }),
                    language: language,
                    areaId: kind == "icloud" ? "area-1" : nil,
                )
                let data = try JSONEncoder().encode(record)
                try data.write(to: bridgeStateURL.appendingPathComponent("active-area.json"), options: .atomic)
                store.invalidateAreaCache()
            }

            /// FlowDown says that the copy is there, for the account whose data is open.
            func publishCopy(isComplete: Bool = true, areaId: String = "area-1", _ change: (inout FilesCopyState) -> Void = { _ in }) throws {
                var state = FilesCopyState(areaId: areaId, isComplete: isComplete)
                change(&state)
                try state.write(root: copyURL)
                store.invalidateAreaCache()
            }

            func writeTitles(_ entries: [String: TitleBridgeEntry]) throws {
                let file = TitleBridgeFile(
                    version: 1,
                    updatedAtMs: ConversationTimestamp.milliseconds(of: nowBox.withLock { $0 }),
                    entries: entries,
                )
                let data = try JSONEncoder().encode(file)
                try data.write(to: bridgeStateURL.appendingPathComponent("titles.json"), options: .atomic)
            }

            func createConversationPackage(
                in areaRoot: URL,
                id: String,
                creationMs: Int64,
                title: String? = nil,
                messages: [(id: String, parentId: String?, text: String, ms: Int64)] = [],
                attachments: [String: Data] = [:],
            ) throws -> (url: URL, relPath: String) {
                let convRoot = areaRoot.appendingPathComponent("Conversations", isDirectory: true)
                let relPath = ConversationPackage.relativePath(conversationId: id, creationMilliseconds: creationMs)
                let pkgURL = convRoot.appendingPathComponent(relPath, isDirectory: true)

                let header = PISessionHeader(id: id.lowercased(), timestamp: ConversationTimestamp.string(milliseconds: creationMs))
                var data = try ConversationFileWriter.newFile(header: header)
                var lastId: String?
                for msg in messages {
                    let entry = ConversationEntry(
                        id: msg.id,
                        parentId: msg.parentId ?? lastId,
                        timestamp: ConversationTimestamp.string(milliseconds: msg.ms),
                        body: .message(.user(PIUserMessage(content: .text(msg.text), timestamp: msg.ms))),
                    )
                    data = try ConversationFileWriter.appending(entry, to: data)
                    lastId = msg.id
                }
                if let title {
                    let titleMs = (messages.map(\.ms).max() ?? creationMs) + 10
                    let infoEntry = ConversationEntry(
                        id: UUID().uuidString.lowercased(),
                        parentId: lastId,
                        timestamp: ConversationTimestamp.string(milliseconds: titleMs),
                        body: .sessionInfo(name: title),
                    )
                    data = try ConversationFileWriter.appending(infoEntry, to: data)
                }
                try ConversationPackage.write(jsonl: data, attachments: attachments, to: pkgURL)
                return (pkgURL, relPath)
            }

            func writeCloudModelPlist(
                in areaRoot: URL,
                objectId: String,
                name: String,
                endpoint: String = "https://api.example.com/v1/chat/completions",
                modelListEndpoint: String = "$INFERENCE_ENDPOINT$/../../models",
                token: String = "",
                headers: [String: String] = [:],
                bodyFields: String = "",
                modelIdentifier: String = "gpt-test",
                comment: String = "",
                modifiedMs: Int64 = 1_700_000_000_000,
            ) throws -> URL {
                let modelsDir = areaRoot.appendingPathComponent("Models", isDirectory: true)
                try FileManager.default.createDirectory(at: modelsDir, withIntermediateDirectories: true)
                let model = CloudModelFile(
                    objectId: objectId,
                    deviceId: "test-device",
                    model_identifier: modelIdentifier,
                    model_list_endpoint: modelListEndpoint,
                    creation: Date(timeIntervalSince1970: 1_700_000_000),
                    modified: Date(timeIntervalSince1970: TimeInterval(modifiedMs) / 1000.0),
                    removed: false,
                    endpoint: endpoint,
                    token: token,
                    headers: headers,
                    bodyFields: bodyFields,
                    capabilities: [.tool],
                    context: .medium_64k,
                    temperature_preference: .inherit,
                    response_format: .chatCompletions,
                    comment: comment,
                    name: name,
                    modifiedMs: modifiedMs,
                    hasSecret: true,
                )
                let url = modelsDir.appendingPathComponent("\(objectId).fdmodel", isDirectory: false)
                try model.encode().write(to: url, options: .atomic)
                return url
            }
        }

        // MARK: - 1. Root Listing, Localization, Collision Avoidance & Virtual Root Protection

        @Test
        func `root listing shows existing shared files plus four protected virtual roots`() throws {
            let f = try Fixture()
            defer { f.cleanup() }

            _ = try f.store.sharedFolder.createDirectory(named: "导出", in: "/")
            _ = try f.store.sharedFolder.createDirectory(named: "生成的图片", in: "/")
            try Data("hello".utf8).write(to: f.sharedFolderURL.appendingPathComponent("user-note.txt"))
            // .fp-mirror must stay hidden and inaccessible as a regular shared folder item
            try FileManager.default.createDirectory(at: f.mirrorRootURL, withIntermediateDirectories: true)
            try Data("cache".utf8).write(to: f.mirrorRootURL.appendingPathComponent("temp.txt"))

            let rootChildren = try f.store.children(of: .rootContainer)
            let names = Set(rootChildren.map(\.name))
            #expect(names.contains("导出"))
            #expect(names.contains("生成的图片"))
            #expect(names.contains("user-note.txt"))
            #expect(names.contains("Conversations"))
            #expect(names.contains("Cloud Models"))
            #expect(names.contains("Subscription Models"))
            #expect(names.contains("Local Models"))
            #expect(!names.contains(".fp-mirror"))

            #expect(f.store.sharedFolder.url(for: "/.fp-mirror") == nil)
            #expect(f.store.sharedFolder.url(for: "/.fp-mirror/temp.txt") == nil)
            #expect(f.store.sharedFolder.identifier(for: f.mirrorRootURL.appendingPathComponent("temp.txt")) == nil)

            // Virtual roots have restricted capabilities and reject delete/trash/rename/reparent.
            for kind in MappedRootKind.allCases {
                let entry = try f.store.entry(for: kind.itemIdentifier)
                #expect(entry.capabilities == [.allowsContentEnumerating, .allowsAddingSubItems])
                let item = FileProviderItem.make(entry: entry, rootName: "FlowDown")
                #expect(!item.responds(to: #selector(getter: NSFileProviderItemProtocol.isDownloaded)))

                #expect(throws: MappedFileProviderError.protectedItem(kind.rawValue)) {
                    _ = try f.store.deleteItem(withIdentifier: kind.itemIdentifier)
                }
                #expect(throws: MappedFileProviderError.protectedItem(kind.rawValue)) {
                    _ = try f.store.trashItem(withIdentifier: kind.itemIdentifier)
                }
                #expect(throws: MappedFileProviderError.protectedItem(kind.rawValue)) {
                    _ = try f.store.renameItem(withIdentifier: kind.itemIdentifier, toName: "Hacked")
                }
                #expect(throws: MappedFileProviderError.protectedItem(kind.rawValue)) {
                    _ = try f.store.reparentItem(withIdentifier: kind.itemIdentifier, toParentItemWithIdentifier: .rootContainer, newName: "Moved")
                }
            }

            // Localization check (zh-Hans, zh-Hant, en)
            f.languageBox.withLock { $0 = "zh-Hans" }
            let zhHans = f.store.virtualRootDisplayNames()
            #expect(zhHans[.conversations] == "对话")
            #expect(zhHans[.cloudModels] == "云端模型")
            #expect(zhHans[.subscriptionModels] == "订阅模型")
            #expect(zhHans[.localModels] == "本地模型")

            f.languageBox.withLock { $0 = "zh-Hant" }
            let zhHant = f.store.virtualRootDisplayNames()
            #expect(zhHant[.conversations] == "對話")
            #expect(zhHant[.cloudModels] == "雲端模型")
            #expect(zhHant[.subscriptionModels] == "訂閱模型")
            #expect(zhHant[.localModels] == "本機模型")

            // Disambiguation when a user already has a local folder named "Conversations"
            f.languageBox.withLock { $0 = "en" }
            _ = try f.store.sharedFolder.createDirectory(named: "Conversations", in: "/")
            let disambiguated = f.store.virtualRootDisplayNames()
            #expect(disambiguated[.conversations] != "Conversations")
            #expect(disambiguated[.conversations] == "Conversations (FlowDown)")
        }

        // MARK: - 2. Conversations Listing, Sanitization, Disambiguation & Fallbacks

        @Test
        func `conversations listing sanitizes titles disambiguates collisions and falls back without titles json`() throws {
            let f = try Fixture()
            defer { f.cleanup() }
            try f.writeActiveArea(kind: "local")

            let dayMs: Int64 = 1_766_400_000_000 // 2025-12-22T10:40:00.000Z
            let id1 = "11111111-1111-4111-8111-111111111111"
            let id2 = "22222222-2222-4222-8222-222222222222"
            let id3 = "33333333-3333-4333-8333-333333333333"
            let id4 = "44444444-4444-4444-8444-444444444444"
            let id5 = "55555555-5555-4555-8555-555555555555"

            // 1. Long emoji + CJK + illegal chars title via titles.json
            let (_, rel1) = try f.createConversationPackage(in: f.localDataURL, id: id1, creationMs: dayMs)
            // 2 & 3. Duplicate titles in the same day folder
            let (_, rel2) = try f.createConversationPackage(in: f.localDataURL, id: id2, creationMs: dayMs + 1000)
            let (_, rel3) = try f.createConversationPackage(in: f.localDataURL, id: id3, creationMs: dayMs + 2000)
            // 4. Missing from titles.json -> fallback to conversation.jsonl session_info title
            let (_, rel4) = try f.createConversationPackage(in: f.localDataURL, id: id4, creationMs: dayMs + 3000, title: "JSONL Fallback Title")
            // 5. Missing from titles.json AND no session_info -> fallback to package basename
            let (pkg5URL, rel5) = try f.createConversationPackage(in: f.localDataURL, id: id5, creationMs: dayMs + 4000, title: nil)

            let longEmojiCJKTitle = "..  🚀/分析:设计文档\u{0007} " + String(repeating: "中文测试🎉", count: 20) + " ..."
            try f.writeTitles([
                rel1: TitleBridgeEntry(id: id1, title: longEmojiCJKTitle, creationMs: dayMs, modifiedMs: dayMs + 500),
                rel2: TitleBridgeEntry(id: id2, title: "Daily Standup", creationMs: dayMs + 1000, modifiedMs: dayMs + 1500),
                rel3: TitleBridgeEntry(id: id3, title: "Daily Standup", creationMs: dayMs + 2000, modifiedMs: dayMs + 2500),
            ])

            // Verify DataAreaRegistry local-state is registered to bridgeState/local-state (never inside data area!)
            let months = try f.store.children(of: MappedRootKind.conversations.itemIdentifier)
            #expect(months.map(\.name) == ["2025-12"])
            #expect(months[0].identifier == "convdir:2025-12")

            let convRoot = f.localDataURL.appendingPathComponent("Conversations", isDirectory: true)
            #expect(FDConvStore.localStateFolder(forRoot: convRoot).standardizedFileURL == f.bridgeStateURL.appendingPathComponent("local-state", isDirectory: true).standardizedFileURL)

            let days = try f.store.children(of: NSFileProviderItemIdentifier("convdir:2025-12"))
            #expect(days.map(\.name) == ["2025-12-22"])

            let packages = try f.store.children(of: NSFileProviderItemIdentifier("convdir:2025-12/2025-12-22"))
            #expect(packages.count == 10)
            let byId = Dictionary(uniqueKeysWithValues: packages.map { ($0.identifier, $0) })

            let e1 = try #require(byId["convpkg:\(rel1)"])
            #expect(e1.name.hasSuffix(".fdconv"))
            #expect(e1.name.utf8.count <= 120)
            #expect(!e1.name.hasPrefix("."))
            #expect(!e1.name.contains("/"))
            #expect(!e1.name.contains(":"))
            #expect(!e1.name.contains("\u{0007}"))
            #expect(e1.name.contains("🚀-分析-设计文档-"))
            #expect(!e1.isDirectory)
            #expect(e1.isDownloaded == nil) // LocalData -> nil so Files does NOT show cloud download badges!

            let item1 = FileProviderItem.make(entry: e1, rootName: "FlowDown")
            #expect(item1.contentType == (UTType("wiki.qaq.fdconv") ?? .package))
            #expect(!item1.responds(to: #selector(getter: NSFileProviderItemProtocol.isDownloaded)))

            let e2 = try #require(byId["convpkg:\(rel2)"])
            let e3 = try #require(byId["convpkg:\(rel3)"])
            #expect(e2.name == "Daily Standup (22222222).fdconv")
            #expect(e3.name == "Daily Standup (33333333).fdconv")

            let e4 = try #require(byId["convpkg:\(rel4)"])
            #expect(e4.name == "JSONL Fallback Title.fdconv")

            let e5 = try #require(byId["convpkg:\(rel5)"])
            #expect(e5.name == pkg5URL.lastPathComponent)
        }

        // MARK: - 3. Evicted .icloud Placeholder Listing (Zero Materialization) & On-Demand Download

        @Test
        func `a conversation that is not downloaded is listed as such and opens once FlowDown has it`() throws {
            let f = try Fixture()
            defer { f.cleanup() }
            try f.writeActiveArea(kind: "icloud")
            try f.publishCopy()

            let creationMs: Int64 = 1_797_926_667_000
            let convId = "a1b2c3d4-0000-4000-8000-000000000001"
            let (package, relPath) = try f.createConversationPackage(in: f.copyURL, id: convId, creationMs: creationMs)
            let whole = f.tempRoot.appendingPathComponent("whole.fdconv")
            try FileManager.default.moveItem(at: package, to: whole)
            try Data().write(to: FilesCopy.placeholderURL(for: package))
            try f.writeTitles([
                relPath: TitleBridgeEntry(id: convId, title: "Cloud Evicted Chat", creationMs: creationMs, modifiedMs: creationMs),
            ])

            let folder = NSFileProviderItemIdentifier("convdir:\((relPath as NSString).deletingLastPathComponent)")
            let entries = try f.store.children(of: folder)
            #expect(entries.count == 2)
            let evicted = try #require(entries.first)
            #expect(evicted.identifier == "convpkg:\(relPath)")
            #expect(evicted.name == "Cloud Evicted Chat.fdconv")
            #expect(evicted.isDownloaded == false)

            let fpItem = FileProviderItem.make(entry: evicted, rootName: "FlowDown")
            let ubiquitous = try #require(fpItem as? UbiquitousFileProviderItem)
            // Files marks an item that does not say so as waiting to be uploaded.
            #expect(ubiquitous.isUploaded)
            #expect(ubiquitous.responds(to: #selector(getter: NSFileProviderItemProtocol.isDownloaded)))
            #expect(ubiquitous.isDownloaded == false)
            #expect(f.darwinNotifyCount.withLock { $0 } == 0)

            let mirrorURL = try #require(f.store.urlForItem(withPersistentIdentifier: evicted.itemIdentifier))
            #expect(mirrorURL.path.hasPrefix(f.mirrorRootURL.path))
            let error = #expect(throws: MappedFileProviderError.self) { try f.store.startProvidingItem(at: mirrorURL) }
            guard case .serverUnreachable? = error else {
                Issue.record("\(String(describing: error))")
                return
            }
            #expect(f.darwinNotifyCount.withLock { $0 } == 1)
            #expect(f.requests.all().isEmpty)

            try FilesCopy.swap(whole, into: package)
            try FileManager.default.removeItem(at: FilesCopy.placeholderURL(for: package))
            #expect(try f.store.entry(for: evicted.itemIdentifier).isDownloaded == true)
            try f.store.startProvidingItem(at: mirrorURL)
            #expect(FileManager.default.fileExists(atPath: ConversationPackage.jsonlURL(package: mirrorURL).path))
        }

        // MARK: - 4. Materialize + Edit Write-Back (Merge Concurrent Edits & Reject Corrupt JSONL)

        @Test
        func `materialize and itemChanged merge concurrent messages and reject corrupt jsonl`() throws {
            let f = try Fixture()
            defer { f.cleanup() }
            try f.writeActiveArea(kind: "local")

            let convId = "aaaa1111-2222-4333-8444-555566667777"
            let baseMs: Int64 = 1_766_400_000_000
            let (realPkgURL, relPath) = try f.createConversationPackage(
                in: f.localDataURL,
                id: convId,
                creationMs: baseMs,
                title: "Editable Chat",
                messages: [
                    (id: "m1", parentId: nil, text: "Hello", ms: baseMs + 100),
                ],
            )
            let itemID = NSFileProviderItemIdentifier("convpkg:\(relPath)")
            let mirrorURL = try #require(f.store.urlForItem(withPersistentIdentifier: itemID))
            #expect(mirrorURL.path.hasPrefix(f.mirrorRootURL.path))
            #expect(mirrorURL.lastPathComponent == "Editable Chat.fdconv")

            try f.store.startProvidingItem(at: mirrorURL)
            #expect(FileManager.default.fileExists(atPath: ConversationPackage.jsonlURL(package: mirrorURL).path))

            // Verify persistentIdentifierForItem works on a brand-new store instance (cold process restart!)
            let freshStore = f.makeStore()
            defer { freshStore.unregisterLocalStateRegistrations() }
            #expect(freshStore.persistentIdentifierForItem(at: mirrorURL) == itemID)

            // Concurrent write by FlowDown directly into real package
            let flowdownMsg = ConversationEntry(
                id: "m-flowdown",
                parentId: "m1",
                timestamp: ConversationTimestamp.string(milliseconds: baseMs + 200),
                body: .message(.user(PIUserMessage(content: .text("Written by FlowDown"), timestamp: baseMs + 200))),
            )
            try ConversationFileWriter.append(flowdownMsg, toFileAt: ConversationPackage.jsonlURL(package: realPkgURL))

            // External edit into materialized mirror + new attachment
            let externalMsg = ConversationEntry(
                id: "m-external",
                parentId: "m1",
                timestamp: ConversationTimestamp.string(milliseconds: baseMs + 300),
                body: .message(.user(PIUserMessage(content: .text("Written by External App"), timestamp: baseMs + 300))),
            )
            try ConversationFileWriter.append(externalMsg, toFileAt: ConversationPackage.jsonlURL(package: mirrorURL))
            let mirrorAttDir = mirrorURL.appendingPathComponent("attachments", isDirectory: true)
            try FileManager.default.createDirectory(at: mirrorAttDir, withIntermediateDirectories: true)
            try Data("img-bytes".utf8).write(to: mirrorAttDir.appendingPathComponent("abc123.png"))

            let notifyBefore = f.darwinNotifyCount.withLock { $0 }
            _ = try f.store.itemChanged(at: mirrorURL)
            #expect(f.darwinNotifyCount.withLock { $0 } == notifyBefore + 1)

            // Both concurrent messages AND the new attachment must exist in real package!
            let mergedData = try Data(contentsOf: ConversationPackage.jsonlURL(package: realPkgURL))
            let mergedParsed = ConversationFileContents.parse(mergedData)
            let mergedIds = Set(mergedParsed.lines.compactMap(\.id))
            #expect(mergedIds.contains("m1"))
            #expect(mergedIds.contains("m-flowdown"))
            #expect(mergedIds.contains("m-external"))
            #expect(FileManager.default.fileExists(atPath: realPkgURL.appendingPathComponent("attachments/abc123.png").path))

            // Corrupt JSONL edit must be rejected without damaging real package!
            try Data("THIS IS NOT VALID JSONL\n{broken".utf8).write(to: ConversationPackage.jsonlURL(package: mirrorURL))
            #expect(throws: Error.self) {
                _ = try f.store.itemChanged(at: mirrorURL)
            }
            let intactData = try Data(contentsOf: ConversationPackage.jsonlURL(package: realPkgURL))
            #expect(intactData == mergedData)
        }

        // MARK: - 5. Conversation Rename (Updates session_info Without Moving Real Directory)

        @Test
        func `conversation rename updates title in jsonl without renaming on-disk package directory`() throws {
            let f = try Fixture()
            defer { f.cleanup() }
            try f.writeActiveArea(kind: "local")

            let convId = "bbbb1111-2222-4333-8444-555566667777"
            let baseMs: Int64 = 1_766_400_000_000
            let (realPkgURL, relPath) = try f.createConversationPackage(
                in: f.localDataURL,
                id: convId,
                creationMs: baseMs,
                title: "Original Title",
            )
            try f.writeTitles([
                relPath: TitleBridgeEntry(id: convId, title: "Original Title", creationMs: baseMs, modifiedMs: baseMs),
            ])

            let itemID = NSFileProviderItemIdentifier("convpkg:\(relPath)")
            let notifyBefore = f.darwinNotifyCount.withLock { $0 }
            let result = try f.store.renameItem(withIdentifier: itemID, toName: "Brand New Title.fdconv")
            #expect(f.darwinNotifyCount.withLock { $0 } == notifyBefore + 1)

            // Item identifier & real package URL on disk must remain 100% unchanged!
            #expect(result.entry.identifier == itemID.rawValue)
            #expect(result.entry.name == "Brand New Title.fdconv")
            #expect(FileManager.default.fileExists(atPath: realPkgURL.path))

            // conversation.jsonl must now resolve to "Brand New Title" via ConversationInfo
            let jsonlData = try Data(contentsOf: ConversationPackage.jsonlURL(package: realPkgURL))
            let info = ConversationInfo(contents: ConversationFileContents.parse(jsonlData))
            #expect(info.title == "Brand New Title")

            // titles.json cache must also be updated
            let titlesData = try Data(contentsOf: f.bridgeStateURL.appendingPathComponent("titles.json"))
            let titles = try JSONDecoder().decode(TitleBridgeFile.self, from: titlesData)
            #expect(titles.entries[relPath]?.title == "Brand New Title")
        }

        // MARK: - 6. Conversation Delete Writes Deletion Marker FIRST & Removes Real Package

        @Test
        func `conversation delete writes deletion marker first and removes package`() throws {
            let f = try Fixture()
            defer { f.cleanup() }
            try f.writeActiveArea(kind: "local")

            let convId = "cccc1111-2222-4333-8444-555566667777"
            let baseMs: Int64 = 1_766_400_000_000
            let (realPkgURL, relPath) = try f.createConversationPackage(
                in: f.localDataURL,
                id: convId,
                creationMs: baseMs,
                title: "To Delete",
            )
            try f.writeTitles([
                relPath: TitleBridgeEntry(id: convId, title: "To Delete", creationMs: baseMs, modifiedMs: baseMs),
            ])
            let itemID = NSFileProviderItemIdentifier("convpkg:\(relPath)")
            let mirrorURL = try #require(f.store.urlForItem(withPersistentIdentifier: itemID))
            try f.store.startProvidingItem(at: mirrorURL)
            #expect(FileManager.default.fileExists(atPath: mirrorURL.path))

            let notifyBefore = f.darwinNotifyCount.withLock { $0 }
            _ = try f.store.deleteItem(withIdentifier: itemID)
            #expect(f.darwinNotifyCount.withLock { $0 } == notifyBefore + 1)

            // Deletion marker must exist with valid deletedAt timestamp!
            let markerURL = f.localDataURL.appendingPathComponent("Deleted/\(convId)", isDirectory: false)
            #expect(FileManager.default.fileExists(atPath: markerURL.path))
            let markerData = try Data(contentsOf: markerURL)
            let deletedAt = ConversationDeletion.deletedAt(markerData: markerData)
            #expect(deletedAt == ConversationTimestamp.milliseconds(of: f.nowBox.withLock { $0 }))

            // Real package & mirror cache must be removed
            #expect(!FileManager.default.fileExists(atPath: realPkgURL.path))
            #expect(!FileManager.default.fileExists(atPath: mirrorURL.path))
        }

        // MARK: - 7. Copy-In (importDocument) of Deleted Conversation Restores Under Deterministic New ID

        @Test
        func `importDocument of deleted conversation restores under deterministic new ID across devices`() throws {
            let f1 = try Fixture()
            let f2 = try Fixture()
            defer {
                f1.cleanup()
                f2.cleanup()
            }
            try f1.writeActiveArea(kind: "local")
            try f2.writeActiveArea(kind: "local")

            let oldId = "dddd1111-2222-4333-8444-555566667777"
            let creationMs: Int64 = 1_766_400_000_000
            let deletedAtMs: Int64 = 1_766_400_999_000

            // Build a standalone backup .fdconv outside both areas
            let backupArea = f1.tempRoot.appendingPathComponent("BackupSource", isDirectory: true)
            let (backupPkgURL, _) = try f1.createConversationPackage(
                in: backupArea,
                id: oldId,
                creationMs: creationMs,
                title: "Restored Story",
                messages: [
                    (id: "orig-m1", parentId: nil, text: "First", ms: creationMs + 100),
                    (id: "orig-m2", parentId: "orig-m1", text: "Second", ms: creationMs + 200),
                ],
                attachments: ["hash1.txt": Data("attached".utf8)],
            )

            // Write identical deletion markers in both devices' data areas
            for areaRoot in [f1.localDataURL, f2.localDataURL] {
                let markerURL = areaRoot.appendingPathComponent("Deleted/\(oldId)", isDirectory: false)
                try ConversationDeletion.writeMarker(at: markerURL, deletedAt: deletedAtMs)
            }

            // Restore independently on both "devices"
            let imported1 = try f1.store.importDocument(at: backupPkgURL, toParentItemIdentifier: MappedRootKind.conversations.itemIdentifier)
            let imported2 = try f2.store.importDocument(at: backupPkgURL, toParentItemIdentifier: MappedRootKind.conversations.itemIdentifier)

            let expectedNewId = FilesConversationChange.restoredConversationId(oldId: oldId, deletedAtMs: deletedAtMs)
            #expect(expectedNewId != oldId)
            #expect(UUID(uuidString: expectedNewId) != nil)
            #expect(imported1.entry.identifier == imported2.entry.identifier)
            #expect(imported1.entry.name == "Restored Story.fdconv")

            let expectedRel = ConversationPackage.relativePath(conversationId: expectedNewId, creationMilliseconds: creationMs)
            #expect(imported1.entry.identifier == "convpkg:\(expectedRel)")

            let pkg1 = f1.localDataURL.appendingPathComponent("Conversations/\(expectedRel)", isDirectory: true)
            let pkg2 = f2.localDataURL.appendingPathComponent("Conversations/\(expectedRel)", isDirectory: true)
            let data1 = try Data(contentsOf: ConversationPackage.jsonlURL(package: pkg1))
            let data2 = try Data(contentsOf: ConversationPackage.jsonlURL(package: pkg2))
            #expect(data1 == data2)

            let parsed1 = ConversationFileContents.parse(data1)
            #expect(parsed1.header?.id == expectedNewId)
            let ids1 = Set(parsed1.lines.compactMap(\.id))
            #expect(!ids1.contains("orig-m1"))
            #expect(!ids1.contains("orig-m2"))
            // Parent-child chain is preserved with remapped IDs!
            let tree1 = ConversationTree(contents: parsed1)
            #expect(tree1.activePath.count >= 2)
            #expect(FileManager.default.fileExists(atPath: pkg1.appendingPathComponent("attachments/hash1.txt").path))
            // Original deletion marker remains intact
            #expect(FileManager.default.fileExists(atPath: f1.localDataURL.appendingPathComponent("Deleted/\(oldId)").path))
        }

        @Test
        func `importDocument of a friend's copy that went on differently makes a conversation of its own, once`() throws {
            let f = try Fixture()
            defer { f.cleanup() }
            try f.writeActiveArea(kind: "local")
            let id = "dddd2222-2222-4333-8444-555566667777", ms: Int64 = 1_766_400_000_000
            func make(_ root: URL, _ last: String, at lastMs: Int64) throws -> URL {
                try f.createConversationPackage(in: root, id: id, creationMs: ms, messages: [
                    (id: "both", parentId: nil, text: "both", ms: ms + 1), (id: last, parentId: "both", text: last, ms: lastMs),
                ]).url
            }
            let here = try make(f.localDataURL, "mine", at: ms + 2), friend = try make(f.tempRoot.appendingPathComponent("Friend"), "theirs", at: ms + 3)
            let before = try Data(contentsOf: ConversationPackage.jsonlURL(package: here))
            let conversations = MappedRootKind.conversations.itemIdentifier
            let first = try f.store.importDocument(at: friend, toParentItemIdentifier: conversations).entry.identifier
            let second = try f.store.importDocument(at: friend, toParentItemIdentifier: conversations).entry.identifier
            #expect(first == second && !first.hasSuffix(here.lastPathComponent))
            #expect(try Data(contentsOf: ConversationPackage.jsonlURL(package: here)) == before)
            let new = f.localDataURL.appendingPathComponent("Conversations/\(first.dropFirst("convpkg:".count))")
            #expect(try String(decoding: Data(contentsOf: ConversationPackage.jsonlURL(package: new)), as: UTF8.self).contains("theirs"))
        }

        // MARK: - 8. Cloud Models Secret Guard, Listing, Rename, Edit, Delete & Import Rejection

        @Test
        func `cloud models lists every file without its secrets and supports clean rename edit delete and import`() throws {
            let f = try Fixture()
            defer { f.cleanup() }
            try f.writeActiveArea(kind: "local")

            // Clean model (safe LLM bodyFields + Keychain secret placeholder allowed!)
            let cleanId = "model-clean-001"
            let placeholder = CloudModelSecretSanitizer.secretPlaceholder
            let cleanURL = try f.writeCloudModelPlist(
                in: f.localDataURL,
                objectId: cleanId,
                name: "Claude Sonnet",
                endpoint: "https://api.example.com/v1/chat/completions?api_key=\(placeholder)",
                token: "",
                headers: [:],
                bodyFields: #"{"max_tokens":4096,"max_completion_tokens":8192,"temperature":0.7,"api_key":"\#(placeholder)"}"#,
                modifiedMs: 1_700_000_000_000,
            )

            // Secret-bearing models, listed without their secrets (`model files that still hold a key …` opens them).
            _ = try f.writeCloudModelPlist(in: f.localDataURL, objectId: "leak-token", name: "Leak Token", token: "sk-live-secret")
            _ = try f.writeCloudModelPlist(in: f.localDataURL, objectId: "leak-headers", name: "Leak Headers", headers: ["Authorization": "Bearer secret"])
            _ = try f.writeCloudModelPlist(in: f.localDataURL, objectId: "leak-userinfo", name: "Leak Userinfo", endpoint: "https://admin:hunter2@api.example.com/v1")
            _ = try f.writeCloudModelPlist(in: f.localDataURL, objectId: "leak-list-userinfo", name: "Leak List Userinfo", modelListEndpoint: "https://sk-123@api.example.com/models")
            _ = try f.writeCloudModelPlist(in: f.localDataURL, objectId: "leak-query", name: "Leak Query", endpoint: "https://api.example.com/v1?api_key=sk-real-key-999")
            _ = try f.writeCloudModelPlist(in: f.localDataURL, objectId: "leak-body", name: "Leak Body", bodyFields: #"{"nested":{"secret":"top-secret-value"}}"#)
            // Corrupt/unparseable file -> fail-closed!
            let corruptURL = f.localDataURL.appendingPathComponent("Models/corrupt-model.fdmodel")
            try Data("<<<not plist or json>>>".utf8).write(to: corruptURL)

            // Also verify JSON secret guard directly on JSON payloads
            #expect(CloudModelSecretSanitizer.hasPlaintextSecrets(in: Data(#"{"objectId":"j1","token":"sk-1"}"#.utf8)))
            #expect(CloudModelSecretSanitizer.hasPlaintextSecrets(in: Data(#"{"objectId":"j2","headers":{"X-Key":"abc"}}"#.utf8)))
            #expect(CloudModelSecretSanitizer.hasPlaintextSecrets(in: Data(#"{"objectId":"j3","endpoint":"https://u:p@host/v1"}"#.utf8)))
            #expect(CloudModelSecretSanitizer.hasPlaintextSecrets(in: Data(#"{"objectId":"j4","endpoint":"https://host/v1?key=livekey"}"#.utf8)))
            #expect(CloudModelSecretSanitizer.hasPlaintextSecrets(in: Data(#"{"objectId":"j5","bodyFields":"{\"password\":\"p@ss\"}"}"#.utf8)))
            #expect(CloudModelSecretSanitizer.hasPlaintextSecrets(in: Data("not-json".utf8)))
            #expect(!CloudModelSecretSanitizer.hasPlaintextSecrets(in: Data(#"{"objectId":"j6","token":"","headers":{},"endpoint":"https://host/v1","bodyFields":"{\"max_tokens\":1024}"}"#.utf8)))
            // Sanitized placeholder model produced by CloudModelSecretSanitizer must be accepted!
            let rawWithSecrets = CloudModelFile(
                objectId: "sanitized-placeholder-model",
                deviceId: "d",
                model_identifier: "m",
                model_list_endpoint: "https://user:pass@host/models?api_key=canary-list-key",
                creation: Date(),
                modified: Date(),
                endpoint: "https://u:p@host/v1?api_key=canary-ep-key",
                token: "canary-tok",
                headers: ["X-Secret": "canary-hdr"],
                bodyFields: #"{"max_tokens":1024,"api_key":"canary-body-key"}"#,
                name: "Sanitized Model",
            )
            let sanitized = CloudModelSecretSanitizer.sanitize(rawWithSecrets, isInAppEdit: true)
            let sanitizedBytes = try sanitized.file.encode()
            #expect(!CloudModelSecretSanitizer.hasPlaintextSecrets(in: sanitizedBytes))
            #expect(!String(decoding: sanitizedBytes, as: UTF8.self).contains("canary-"))

            let listed = try f.store.children(of: MappedRootKind.cloudModels.itemIdentifier)
            #expect(Set(listed.map(\.name)) == [
                "Claude Sonnet.fdmodel", "Leak Token.fdmodel", "Leak Headers.fdmodel", "Leak Userinfo.fdmodel",
                "Leak List Userinfo.fdmodel", "Leak Query.fdmodel", "Leak Body.fdmodel", "corrupt-model.fdmodel",
            ])
            #expect(listed.filter { $0.capabilities.contains(.allowsWriting) }.map(\.name) == ["Claude Sonnet.fdmodel"])
            let modelEntry = try #require(listed.first { $0.name == "Claude Sonnet.fdmodel" })
            #expect(modelEntry.identifier == "cmodel:\(cleanId).fdmodel")
            #expect(modelEntry.name == "Claude Sonnet.fdmodel")

            // Rename updates name + bumps modifiedMs while keeping <objectId>.fdmodel filename stable!
            let renamed = try f.store.renameItem(withIdentifier: modelEntry.itemIdentifier, toName: "Claude Opus.fdmodel")
            #expect(renamed.entry.identifier == "cmodel:\(cleanId).fdmodel")
            #expect(renamed.entry.name == "Claude Opus.fdmodel")
            #expect(FileManager.default.fileExists(atPath: cleanURL.path))
            let renamedDecoded = try CloudModelFile.decode(from: Data(contentsOf: cleanURL))
            #expect(renamedDecoded.name == "Claude Opus")
            #expect(renamedDecoded.effectiveModifiedMs > 1_700_000_000_000)

            // Materialize + in-place edit (clean succeeds & bumps modifiedMs; secret edit rejected!)
            let mirrorURL = try #require(f.store.urlForItem(withPersistentIdentifier: modelEntry.itemIdentifier))
            try f.store.startProvidingItem(at: mirrorURL)
            var edited = try CloudModelFile.decode(from: Data(contentsOf: mirrorURL))
            let msBeforeEdit = edited.effectiveModifiedMs
            edited.comment = "Updated via Files"
            try edited.encode().write(to: mirrorURL, options: .atomic)
            _ = try f.store.itemChanged(at: mirrorURL)
            let afterEdit = try CloudModelFile.decode(from: Data(contentsOf: cleanURL))
            #expect(afterEdit.comment == "Updated via Files")
            #expect(afterEdit.effectiveModifiedMs > msBeforeEdit)

            // Attempt secret injection via itemChanged -> rejected, real file stays clean!
            var leakedEdit = afterEdit
            leakedEdit.token = "sk-injected-secret"
            try leakedEdit.encode().write(to: mirrorURL, options: .atomic)
            #expect(throws: MappedFileProviderError.plaintextSecretsRejected) {
                _ = try f.store.itemChanged(at: mirrorURL)
            }
            #expect(try CloudModelFile.decode(from: Data(contentsOf: cleanURL)).token.isEmpty)

            // Import rejection for secret-bearing file & acceptance for clean file
            let secretImportURL = f.tempRoot.appendingPathComponent("secret-import.fdmodel")
            let secretModel = CloudModelFile(
                objectId: "import-bad",
                deviceId: "d",
                model_identifier: "m",
                model_list_endpoint: "",
                creation: Date(),
                modified: Date(),
                endpoint: "https://api.example.com/v1?auth=real-secret",
            )
            try secretModel.encode().write(to: secretImportURL, options: .atomic)
            #expect(throws: MappedFileProviderError.plaintextSecretsRejected) {
                _ = try f.store.importDocument(at: secretImportURL, toParentItemIdentifier: MappedRootKind.cloudModels.itemIdentifier)
            }
            #expect(!FileManager.default.fileExists(atPath: f.localDataURL.appendingPathComponent("Models/import-bad.fdmodel").path))

            let cleanImportURL = f.tempRoot.appendingPathComponent("clean-import.fdmodel")
            let cleanModel = CloudModelFile(
                objectId: "import-good",
                deviceId: "d",
                model_identifier: "gpt-4o",
                model_list_endpoint: "",
                creation: Date(),
                modified: Date(),
                endpoint: "https://api.example.com/v1",
                name: "Imported Clean",
            )
            try cleanModel.encode().write(to: cleanImportURL, options: .atomic)
            let imported = try f.store.importDocument(at: cleanImportURL, toParentItemIdentifier: MappedRootKind.cloudModels.itemIdentifier)
            #expect(imported.entry.identifier == "cmodel:import-good.fdmodel")
            #expect(imported.entry.name == "Imported Clean.fdmodel")
            #expect(FileManager.default.fileExists(atPath: f.localDataURL.appendingPathComponent("Models/import-good.fdmodel").path))

            // Delete writes Deleted/<id>.fdmodel marker FIRST and removes real file!
            _ = try f.store.deleteItem(withIdentifier: modelEntry.itemIdentifier)
            #expect(FileManager.default.fileExists(atPath: f.localDataURL.appendingPathComponent("Deleted/\(cleanId).fdmodel").path))
            #expect(!FileManager.default.fileExists(atPath: cleanURL.path))
        }

        // MARK: - 9. Local Models Listing, Create, Import, Materialize, Edit, Rename & Delete

        @Test
        func `local models supports listing create import materialize edit rename and delete`() throws {
            let f = try Fixture()
            defer { f.cleanup() }

            // Absent Models.Local/ returns empty listing without creating the folder!
            #expect(try f.store.children(of: MappedRootKind.localModels.itemIdentifier).isEmpty)
            #expect(!FileManager.default.fileExists(atPath: f.localModelsURL.path))

            // Create directory inside Local Models
            let createdDir = try f.store.createDirectory(withName: "Qwen3-4B", inParentItemIdentifier: MappedRootKind.localModels.itemIdentifier)
            #expect(createdDir.entry.identifier == "lmodel:Qwen3-4B")
            #expect(createdDir.entry.isDirectory)

            // Import a weights/config file into the local model folder
            let srcFile = f.tempRoot.appendingPathComponent("config.json")
            try Data(#"{"model_type":"qwen3"}"#.utf8).write(to: srcFile)
            let imported = try f.store.importDocument(at: srcFile, toParentItemIdentifier: createdDir.entry.itemIdentifier)
            #expect(imported.entry.identifier == "lmodel:Qwen3-4B/config.json")

            // Materialize + edit write-back
            let mirrorURL = try #require(f.store.urlForItem(withPersistentIdentifier: imported.entry.itemIdentifier))
            try f.store.startProvidingItem(at: mirrorURL)
            try Data(#"{"model_type":"qwen3","edited":true}"#.utf8).write(to: mirrorURL, options: .atomic)
            _ = try f.store.itemChanged(at: mirrorURL)
            let persisted = try String(contentsOf: f.localModelsURL.appendingPathComponent("Qwen3-4B/config.json"), encoding: .utf8)
            #expect(persisted.contains(#""edited":true"#))

            // Rename model folder
            let renamed = try f.store.renameItem(withIdentifier: createdDir.entry.itemIdentifier, toName: "Qwen3-4B-MLX")
            #expect(renamed.entry.identifier == "lmodel:Qwen3-4B-MLX")
            #expect(FileManager.default.fileExists(atPath: f.localModelsURL.appendingPathComponent("Qwen3-4B-MLX/config.json").path))
            #expect(!FileManager.default.fileExists(atPath: f.localModelsURL.appendingPathComponent("Qwen3-4B").path))

            // Delete model folder
            _ = try f.store.deleteItem(withIdentifier: renamed.entry.itemIdentifier)
            #expect(try f.store.children(of: MappedRootKind.localModels.itemIdentifier).isEmpty)
        }

        /// A model as it is on disk: `manifest` and `content` in a folder of this name.
        private func writeModel(in folder: URL, name: String, id: String = "model-1", size: UInt64 = 4_000_000_000) throws -> URL {
            let model = LocalModel(id: id, model_identifier: "mlx-community/Qwen3-4B-4bit", downloaded: Date(timeIntervalSince1970: 1_700_000_000), size: size, capabilities: [])
            let url = folder.appendingPathComponent(name, isDirectory: true)
            for part in ["manifest", "content"] {
                try FileManager.default.createDirectory(at: url.appendingPathComponent(part, isDirectory: true), withIntermediateDirectories: true)
            }
            try PropertyListEncoder().encode(model).write(to: url.appendingPathComponent("manifest/info.plist"), options: .atomic)
            try Data("weights".utf8).write(to: url.appendingPathComponent("content/weights.bin"))
            return url
        }

        @Test
        func `a model package is one item that can be read, renamed, moved and deleted, and nothing else`() throws {
            let f = try Fixture()
            defer { f.cleanup() }
            let root = MappedRootKind.localModels.itemIdentifier
            let real = try writeModel(in: f.localModelsURL, name: "Qwen3-4B-4bit.fdlm")
            _ = try writeModel(in: f.localModelsURL, name: "My Model", id: "model-2")

            let listed = try f.store.children(of: root)
            #expect(listed.map(\.name) == ["My Model", "Qwen3-4B-4bit.fdlm"])
            let package = try #require(listed.last)
            #expect(package.identifier == "lmodel:Qwen3-4B-4bit.fdlm" && !package.isDirectory && package.childCount == nil)
            #expect(package.typeIdentifier == "wiki.qaq.fdlm" && package.size == 4_000_000_000)
            #expect(package.capabilities == [.allowsReading, .allowsRenaming, .allowsReparenting, .allowsDeleting])
            let item = FileProviderItem.make(entry: package, rootName: "FlowDown")
            #expect(item.contentType.conforms(to: .package) && item.documentSize == 4_000_000_000)

            // A folder a person named keeps working as a folder.
            let folder = try #require(listed.first)
            #expect(folder.isDirectory && folder.childCount == 2)
            #expect(try f.store.children(of: folder.itemIdentifier).map(\.name) == ["content", "manifest"])

            // Nothing in the package is an item, for lists as well as for an identifier from before it was one.
            #expect(!f.store.workingSet().entries.contains { $0.identifier.hasPrefix("lmodel:Qwen3-4B-4bit.fdlm/") })
            let inside = NSFileProviderItemIdentifier("lmodel:Qwen3-4B-4bit.fdlm/content")
            #expect(throws: SharedFilesError.notADirectory(package.identifier)) { try f.store.children(of: package.itemIdentifier) }
            #expect(throws: SharedFilesError.noSuchItem(inside.rawValue)) { try f.store.entry(for: inside) }
            #expect(throws: SharedFilesError.noSuchItem(inside.rawValue)) { try f.store.deleteItem(withIdentifier: inside) }
            #expect(f.store.urlForItem(withPersistentIdentifier: inside) == nil)
            let file = f.tempRoot.appendingPathComponent("config.json")
            try Data("{}".utf8).write(to: file)
            #expect(throws: SharedFilesError.notADirectory(package.identifier)) { try f.store.importDocument(at: file, toParentItemIdentifier: package.itemIdentifier) }
            #expect(throws: SharedFilesError.notADirectory(package.identifier)) { try f.store.createDirectory(withName: "New", inParentItemIdentifier: package.itemIdentifier) }
            #expect(throws: SharedFilesError.notADirectory(package.identifier)) {
                try f.store.reparentItem(withIdentifier: folder.itemIdentifier, toParentItemWithIdentifier: package.itemIdentifier, newName: nil)
            }

            // Handed out whole. What another app writes into the copy never gets into the model.
            let mirror = try #require(f.store.urlForItem(withPersistentIdentifier: package.itemIdentifier))
            #expect(mirror.lastPathComponent == "Qwen3-4B-4bit.fdlm")
            try f.store.startProvidingItem(at: mirror)
            #expect(try Data(contentsOf: mirror.appendingPathComponent("content/weights.bin")) == Data("weights".utf8))
            try Data("changed".utf8).write(to: mirror.appendingPathComponent("content/weights.bin"))
            #expect(f.store.saveChange(at: mirror) == [package.itemIdentifier])
            #expect(try Data(contentsOf: real.appendingPathComponent("content/weights.bin")) == Data("weights".utf8))
            #expect(try f.store.entry(for: package.itemIdentifier).unsavedReason == nil)
            // A store that starts anew finds the item of the copy again.
            #expect(f.makeStore().persistentIdentifierForItem(at: mirror) == package.itemIdentifier)

            // Settings changed in FlowDown are a new version, although the folder itself did not change.
            let settings = real.appendingPathComponent("manifest/info.plist")
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: 3600)], ofItemAtPath: settings.path)
            #expect(try f.store.entry(for: package.itemIdentifier).contentVersion != package.contentVersion)

            // Files may leave the extension out of the new name.
            let renamed = try f.store.renameItem(withIdentifier: package.itemIdentifier, toName: "Favourite 2.5")
            #expect(renamed.entry.identifier == "lmodel:Favourite 2.5.fdlm" && !renamed.entry.isDirectory)
            let again = try f.store.renameItem(withIdentifier: renamed.entry.itemIdentifier, toName: "Best.fdlm")
            #expect(again.entry.identifier == "lmodel:Best.fdlm")
            _ = try f.store.deleteItem(withIdentifier: again.entry.itemIdentifier)
            #expect(try f.store.children(of: root).map(\.name) == ["My Model"])
        }

        @Test
        func `a model put into Local Models is there in one step or not at all`() throws {
            let f = try Fixture()
            defer { f.cleanup() }
            let root = MappedRootKind.localModels.itemIdentifier
            let source = try writeModel(in: f.tempRoot, name: "Qwen3.fdlm")
            let imported = try f.store.importDocument(at: source, toParentItemIdentifier: root)
            #expect(imported.entry.identifier == "lmodel:Qwen3.fdlm" && imported.entry.size == 4_000_000_000)
            #expect(LocalModelFolders(directory: f.localModelsURL).refresh().models.map(\.id) == ["model-1"])
            #expect(FileManager.default.fileExists(atPath: source.path))

            // Cut off in the middle of the content: a file in it cannot be read.
            let broken = try writeModel(in: f.tempRoot, name: "Broken.fdlm", id: "model-2")
            let weights = broken.appendingPathComponent("content/weights.bin")
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: weights.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: weights.path) }
            #expect(throws: (any Error).self) { try f.store.importDocument(at: broken, toParentItemIdentifier: root) }
            #expect(try FileManager.default.contentsOfDirectory(atPath: f.localModelsURL.path) == ["Qwen3.fdlm"])
        }

        @Test
        func `a plain folder does not become a package, and a package stays where FlowDown finds it`() throws {
            let f = try Fixture()
            defer { f.cleanup() }
            let root = MappedRootKind.localModels.itemIdentifier
            let folder = try f.store.createDirectory(withName: "Group", inParentItemIdentifier: root).entry
            _ = try writeModel(in: f.localModelsURL.appendingPathComponent("Group"), name: "One.fdlm")
            _ = try writeModel(in: f.localModelsURL.appendingPathComponent("Group"), name: "Two", id: "model-2")
            #expect(throws: SharedFilesError.invalidName("Group.fdlm")) { try f.store.renameItem(withIdentifier: folder.itemIdentifier, toName: "Group.fdlm") }
            #expect(throws: SharedFilesError.invalidName("New.fdlm")) { try f.store.createDirectory(withName: "New.fdlm", inParentItemIdentifier: root) }
            #expect(try f.store.children(of: folder.itemIdentifier).map(\.name) == ["One.fdlm", "Two"])
            // One from before can be undone.
            try FileManager.default.createDirectory(at: f.localModelsURL.appendingPathComponent("Old.fdlm/Inside"), withIntermediateDirectories: true)
            let undone = try f.store.renameItem(withIdentifier: NSFileProviderItemIdentifier("lmodel:Old.fdlm"), toName: "Old").entry
            #expect(undone.name == "Old" && undone.isDirectory)

            // A model with a name of its own becomes a package. In a folder it can be renamed and taken out, not put in.
            let two = try f.store.renameItem(withIdentifier: NSFileProviderItemIdentifier("lmodel:Group/Two"), toName: "Two.fdlm").entry
            #expect(two.identifier == "lmodel:Group/Two.fdlm")
            let top = try f.store.reparentItem(withIdentifier: two.itemIdentifier, toParentItemWithIdentifier: root, newName: nil).entry
            #expect(top.identifier == "lmodel:Two.fdlm")
            #expect(throws: MappedFileProviderError.protectedItem("lmodel:Two.fdlm")) {
                try f.store.reparentItem(withIdentifier: top.itemIdentifier, toParentItemWithIdentifier: folder.itemIdentifier, newName: nil)
            }
            #expect(try f.store.children(of: root).map(\.name) == ["Group", "Old", "Two.fdlm"])
        }

        @Test
        func `an import that was cut off is found again, and links are refused`() throws {
            let f = try Fixture()
            defer { f.cleanup() }
            let temporary = f.tempRoot.appendingPathComponent("tmp")
            let left = try writeModel(in: temporary, name: "model-import-\(UUID().uuidString)")
            _ = try writeModel(in: temporary, name: "Other.fdlm")
            #expect(MappedFileProviderStore.interruptedImports(in: temporary).map(\.lastPathComponent) == [left.lastPathComponent])

            let before = MappedFileProviderStore.interruptedImports().count
            let linked = try writeModel(in: f.tempRoot, name: "Linked.fdlm")
            try FileManager.default.createSymbolicLink(at: linked.appendingPathComponent("content/notes.txt"), withDestinationURL: temporary)
            #expect(throws: (any Error).self) { try f.store.importDocument(at: linked, toParentItemIdentifier: MappedRootKind.localModels.itemIdentifier) }
            #expect(try FileManager.default.contentsOfDirectory(atPath: f.localModelsURL.path).isEmpty)
            #expect(MappedFileProviderStore.interruptedImports().count == before)
        }

        @Test
        func `a file saved after its model got a name does not bring the old folder back`() throws {
            let f = try Fixture()
            defer { f.cleanup() }
            let folder = try writeModel(in: f.localModelsURL, name: "model-1")
            let config = NSFileProviderItemIdentifier("lmodel:model-1/content/weights.bin")
            let mirror = try #require(f.store.urlForItem(withPersistentIdentifier: config))
            try f.store.startProvidingItem(at: mirror)

            #expect(LocalModelFolders(directory: f.localModelsURL, namesPackages: true).adoptPackageNames() == 1)
            try Data("edited".utf8).write(to: mirror, options: .atomic)
            _ = f.store.saveChange(at: mirror)
            #expect(try FileManager.default.contentsOfDirectory(atPath: f.localModelsURL.path) == ["Qwen3-4B-4bit.fdlm"])
            #expect(!FileManager.default.fileExists(atPath: folder.path))
            // The change is kept aside.
            let kept = try FileManager.default.contentsOfDirectory(atPath: f.bridgeStateURL.appendingPathComponent("Unsaved").path)
            #expect(kept.count == 1 && kept.first?.hasSuffix("weights.bin") == true)
        }

        // MARK: - 10. stopProvidingItem Cleans ONLY .fp-mirror Cache and Never Touches Real Files

        @Test
        func `stopProvidingItem removes mirror cache only and never deletes real source files`() throws {
            let f = try Fixture()
            defer { f.cleanup() }
            try f.writeActiveArea(kind: "local")

            // Real shared folder file
            let realSharedFile = f.sharedFolderURL.appendingPathComponent("keep-me.txt")
            try Data("precious".utf8).write(to: realSharedFile)

            // Real conversation package + materialized mirror
            let convId = "eeee1111-2222-4333-8444-555566667777"
            let (realPkgURL, relPath) = try f.createConversationPackage(in: f.localDataURL, id: convId, creationMs: 1_766_400_000_000, title: "Safe Conv")
            let convID = NSFileProviderItemIdentifier("convpkg:\(relPath)")
            let convMirrorURL = try #require(f.store.urlForItem(withPersistentIdentifier: convID))
            try f.store.startProvidingItem(at: convMirrorURL)
            #expect(FileManager.default.fileExists(atPath: convMirrorURL.path))

            // Real cloud model + materialized mirror
            let realModelURL = try f.writeCloudModelPlist(in: f.localDataURL, objectId: "safe-model", name: "Safe Model")
            let modelID = NSFileProviderItemIdentifier("cmodel:safe-model.fdmodel")
            let modelMirrorURL = try #require(f.store.urlForItem(withPersistentIdentifier: modelID))
            try f.store.startProvidingItem(at: modelMirrorURL)
            #expect(FileManager.default.fileExists(atPath: modelMirrorURL.path))

            // Evict mirror copies -> mirror files removed, real files stay untouched!
            f.store.stopProvidingItem(at: convMirrorURL)
            f.store.stopProvidingItem(at: modelMirrorURL)
            #expect(!FileManager.default.fileExists(atPath: convMirrorURL.path))
            #expect(!FileManager.default.fileExists(atPath: modelMirrorURL.path))
            #expect(FileManager.default.fileExists(atPath: realPkgURL.path))
            #expect(FileManager.default.fileExists(atPath: realModelURL.path))

            // Calling stopProvidingItem on real files directly must be a complete NO-OP!
            f.store.stopProvidingItem(at: realSharedFile)
            f.store.stopProvidingItem(at: realPkgURL)
            f.store.stopProvidingItem(at: realModelURL)
            #expect(FileManager.default.fileExists(atPath: realSharedFile.path))
            #expect(FileManager.default.fileExists(atPath: realPkgURL.path))
            #expect(FileManager.default.fileExists(atPath: realModelURL.path))
        }

        // MARK: - 11. Entitlements Verification

        @Test
        func `file provider entitlements declare the app group and nothing of iCloud`() throws {
            let testFileURL = URL(fileURLWithPath: #filePath)
            let repoRoot = testFileURL
                .deletingLastPathComponent() // FileProvider/
                .deletingLastPathComponent() // FlowDownUnitTests/
                .deletingLastPathComponent() // repo root
            let entitlementsURL = repoRoot.appendingPathComponent("FlowDownFileProvider/Entitlements.entitlements")
            let data = try Data(contentsOf: entitlementsURL)
            let plist = try #require(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])

            let groups = try #require(plist["com.apple.security.application-groups"] as? [String])
            #expect(groups.contains("group.wiki.qaq"))

            // iCloud does not serve it, and the copy needs none.
            #expect(plist.keys.sorted() == ["com.apple.security.application-groups"])
        }

        // MARK: - 12. The App's Language

        @Test(arguments: [
            ("en", "Conversations", "Cloud Models", "Subscription Models", "Local Models", "FlowDown"),
            ("zh-Hans", "对话", "云端模型", "订阅模型", "本地模型", "浮望"),
            ("zh-Hant", "對話", "雲端模型", "訂閱模型", "本機模型", "浮望"),
            ("ja", "会話", "クラウドモデル", "サブスクリプションモデル", "ローカルモデル", "FlowDown"),
            ("ko", "대화들", "클라우드 모델", "구독 모델", "로컬 모델", "FlowDown"),
            ("de", "Unterhaltungen", "Cloud-Modelle", "Abo-Modelle", "Lokale Modelle", "FlowDown"),
            ("fr", "Conversations", "Modèles cloud", "Modèles d’abonnement", "Modèles locaux", "FlowDown"),
            ("es", "Conversaciones", "Modelos en la nube", "Modelos de suscripción", "Modelos locales", "FlowDown"),
        ])
        func `names and sentences are in the language FlowDown published`(
            language: String, conversations: String, cloudModels: String, subscriptionModels: String, localModels: String, product: String,
        ) throws {
            let f = try Fixture()
            defer { f.cleanup() }
            f.languageBox.withLock { $0 = language == "en" ? "ja" : "en" }
            try f.writeActiveArea(kind: "local", language: language)

            #expect(f.store.text().localization == language)
            #expect(f.store.virtualRootDisplayNames() == [
                .conversations: conversations,
                .cloudModels: cloudModels,
                .subscriptionModels: subscriptionModels,
                .localModels: localModels,
            ])
            #expect(try f.store.entry(for: .rootContainer).name == product)
            let root = FileProviderItem.make(entry: try f.store.entry(for: .rootContainer), rootName: f.store.text().productName)
            #expect(root.filename == product)

            // A folder of the user's own has the name already.
            _ = try f.store.sharedFolder.createDirectory(named: conversations, in: "/")
            #expect(f.store.virtualRootDisplayNames()[.conversations] == "\(conversations) (\(product))")

            let english = FilesText(language: "en", bundle: Self.extensionBundle)
            let unreadable = FilesErrorCause(domain: NSPOSIXErrorDomain, code: 5)
            for reason in [FilesReason.modelKeepsKey, .modelDamaged, .modelUnreadable(unreadable)] {
                let sentence = reason.error(f.store.text()).localizedDescription
                #expect((sentence == reason.error(english).localizedDescription) == (language == "en"), "\(reason) is not translated")
                #expect(!sentence.contains("%@") && !sentence.contains("\u{00B7}"))
                // The system error is for the log only.
                #expect(!sentence.contains(unreadable.domain))
                #expect(reason.logText.contains(unreadable.text) == (reason == .modelUnreadable(unreadable)))
            }
        }

        /// Files picks its own text for a folder by domain and code, and shows no sentence of ours there.
        @Test
        func `each reason for a folder has the error whose text in Files comes closest`() {
            let text = FilesText(language: "zh-Hans", bundle: Self.extensionBundle)
            let expected: [(FilesReason, domain: String, code: Int)] = [
                (.notOpenedYet, NSFileProviderErrorDomain, NSFileProviderError.notAuthenticated.rawValue),
                (.dataUnreadable(FilesErrorCause(domain: NSCocoaErrorDomain, code: 257)), NSFileProviderErrorDomain, NSFileProviderError.cannotSynchronize.rawValue),
            ]
            for (reason, domain, code) in expected {
                let error = reason.error(text)
                #expect(error.domain == domain && error.code == code, "\(reason)")
            }
            let cause = FilesReason.dataUnreadable(FilesErrorCause(domain: NSCocoaErrorDomain, code: 257))
            #expect(cause.logText.contains("NSCocoaErrorDomain 257"))
        }

        @Test(arguments: [
            ("zh-TW", "zh-Hant"), ("zh-HK", "zh-Hant"), ("zh-Hant-HK", "zh-Hant"), ("zh_TW", "zh-Hant"),
            ("zh-CN", "zh-Hans"), ("zh", "zh-Hans"), ("zh-Hans-SG", "zh-Hans"),
            ("en-GB", "en"), ("de-AT", "de"), ("es-419", "es"), ("fr-CA", "fr"), ("ja-JP", "ja"), ("ko-KR", "ko"),
            ("tr", "en"), ("", "en"), (nil, "en"),
        ] as [(String?, String)])
        func `language tags map to the languages that ship`(tag: String?, expected: String) {
            #expect(FilesText.localization(for: tag, in: Self.extensionBundle) == expected)
        }

        @Test
        func `the language follows what FlowDown publishes while the store lives`() throws {
            let f = try Fixture()
            defer { f.cleanup() }
            f.languageBox.withLock { $0 = "ko" }

            // A state written by a version that did not publish the language: today's behaviour.
            let old = Data(#"{"version":1,"kind":"local","isDebug":false,"iCloudFolderName":"FlowDown","updatedAtMs":1}"#.utf8)
            try old.write(to: f.bridgeStateURL.appendingPathComponent("active-area.json"), options: .atomic)
            f.store.invalidateAreaCache()
            #expect(f.store.virtualRootDisplayNames()[.conversations] == "대화들")
            #expect(try f.store.children(of: MappedRootKind.cloudModels.itemIdentifier).isEmpty)

            let snapshots = MappedFilesSnapshotStore()
            let root = FileProviderEnumerator(scope: .container(.rootContainer), store: f.store, snapshotStore: snapshots)
            try f.writeActiveArea(kind: "local", language: "zh-Hans")
            let anchor = try #require(Self.anchor(of: root))
            #expect(Set(Self.items(of: root).items.map(\.filename)).isSuperset(of: ["对话", "云端模型", "订阅模型", "本地模型"]))

            try f.writeActiveArea(kind: "local", language: "en")
            let changes = Self.changes(of: root, from: anchor)
            #expect(Set(changes.updated.map(\.filename)) == ["Conversations", "Cloud Models", "Subscription Models", "Local Models"])
            #expect(changes.deleted.isEmpty && changes.error == nil)
            #expect(f.store.text().productName == "FlowDown")
        }

        // MARK: - 13. Why FlowDown's Data Cannot Be Shown

        private final class Observer: NSObject, NSFileProviderEnumerationObserver, NSFileProviderChangeObserver {
            var items: [NSFileProviderItem] = []
            var updated: [NSFileProviderItem] = []
            var deleted: [NSFileProviderItemIdentifier] = []
            var anchor: Data?
            var error: NSError?
            var isFinished = false

            func didEnumerate(_ updatedItems: [NSFileProviderItem]) { items += updatedItems }
            func finishEnumerating(upTo _: NSFileProviderPage?) { isFinished = true }
            func didUpdate(_ updatedItems: [NSFileProviderItem]) { updated += updatedItems }
            func didDeleteItems(withIdentifiers identifiers: [NSFileProviderItemIdentifier]) { deleted += identifiers }
            func finishEnumeratingChanges(upTo anchor: NSFileProviderSyncAnchor, moreComing _: Bool) {
                self.anchor = anchor.rawValue
                isFinished = true
            }

            func finishEnumeratingWithError(_ error: any Error) {
                self.error = error as NSError
                isFinished = true
            }
        }

        private static func items(of enumerator: FileProviderEnumerator) -> Observer {
            let observer = Observer()
            enumerator.enumerateItems(for: observer, startingAt: NSFileProviderPage(NSFileProviderPage.initialPageSortedByName as Data))
            #expect(observer.isFinished)
            return observer
        }

        private static func changes(of enumerator: FileProviderEnumerator, from anchor: Data) -> Observer {
            let observer = Observer()
            enumerator.enumerateChanges(for: observer, from: NSFileProviderSyncAnchor(anchor))
            #expect(observer.isFinished)
            return observer
        }

        private static func anchor(of enumerator: FileProviderEnumerator) -> Data? {
            let box = OSAllocatedUnfairLock<Data?>(initialState: nil)
            enumerator.currentSyncAnchor { anchor in
                let data = anchor?.rawValue
                box.withLock { $0 = data }
            }
            return box.withLock { $0 }
        }

        enum Trouble: String, CaseIterable, CustomTestStringConvertible {
            case noCopy, partOfCopy, copyOfOtherAccount, damagedCopyState, stateWithoutAccount, neverOpened, onlyEmptyFolders, noLocalFolder, damagedState, damagedStateBesideOldData

            var testDescription: String { rawValue }
            var reason: FilesReason {
                switch self {
                case .noCopy, .partOfCopy, .copyOfOtherAccount, .damagedCopyState, .stateWithoutAccount, .neverOpened, .onlyEmptyFolders: .notOpenedYet
                case .noLocalFolder:
                    .dataUnreadable(FilesErrorCause(domain: NSCocoaErrorDomain, code: CocoaError.fileReadNoSuchFile.rawValue))
                case .damagedState, .damagedStateBesideOldData:
                    .dataUnreadable(FilesErrorCause(domain: NSCocoaErrorDomain, code: CocoaError.coderReadCorrupt.rawValue))
                }
            }
        }

        private func make(_ trouble: Trouble, _ f: Fixture) throws {
            switch trouble {
            case .noCopy, .partOfCopy, .copyOfOtherAccount, .damagedCopyState:
                try f.writeActiveArea(kind: "icloud", language: "zh-Hans")
                guard trouble != .noCopy else { break }
                _ = try f.createConversationPackage(in: f.copyURL, id: "11111111-1111-4111-8111-111111111111", creationMs: 1_766_400_000_000)
                if trouble == .damagedCopyState {
                    try Data("{".utf8).write(to: FilesCopy.stateURL(root: f.copyURL))
                } else {
                    try f.publishCopy(isComplete: trouble != .partOfCopy, areaId: trouble == .copyOfOtherAccount ? "area-2" : "area-1")
                }
            case .stateWithoutAccount:
                // Written by the version before this one, with a copy that cannot be for it.
                f.languageBox.withLock { $0 = "zh-Hans" }
                try f.publishCopy()
                try Data(#"{"version":1,"kind":"icloud","isDebug":false,"iCloudFolderName":"FlowDown","updatedAtMs":1}"#.utf8)
                    .write(to: f.bridgeStateURL.appendingPathComponent("active-area.json"))
            case .neverOpened:
                f.languageBox.withLock { $0 = "zh-Hans" }
            case .onlyEmptyFolders:
                // What stays in LocalData after a switch to iCloud.
                f.languageBox.withLock { $0 = "zh-Hans" }
                for folder in ["Conversations/2025-12", "Models", "Deleted"] {
                    try FileManager.default.createDirectory(at: f.localDataURL.appendingPathComponent(folder), withIntermediateDirectories: true)
                }
                try Data("{}".utf8).write(to: f.localDataURL.appendingPathComponent("format.json"))
            case .noLocalFolder:
                try FileManager.default.removeItem(at: f.localDataURL)
                try f.writeActiveArea(kind: "local", language: "zh-Hans")
            case .damagedState, .damagedStateBesideOldData:
                f.languageBox.withLock { $0 = "zh-Hans" }
                if trouble == .damagedStateBesideOldData {
                    _ = try f.createConversationPackage(in: f.localDataURL, id: "11111111-1111-4111-8111-111111111111", creationMs: 1_766_400_000_000)
                    _ = try f.writeCloudModelPlist(in: f.localDataURL, objectId: "old", name: "Old")
                }
                try Data("{".utf8).write(to: f.bridgeStateURL.appendingPathComponent("active-area.json"))
            }
            f.store.invalidateAreaCache()
        }

        @Test(arguments: Trouble.allCases)
        func `a data area that cannot be used is told and never looks empty or gone`(trouble: Trouble) throws {
            let f = try Fixture()
            defer { f.cleanup() }
            try make(trouble, f)
            let expected = MappedFileProviderError.unavailable(trouble.reason)
            let error = trouble.reason.error(f.store.text())

            let folders = [
                MappedRootKind.conversations.itemIdentifier, MappedRootKind.cloudModels.itemIdentifier,
                MappedRootKind.subscriptionModels.itemIdentifier,
                NSFileProviderItemIdentifier("convdir:2025-12"), NSFileProviderItemIdentifier("convdir:2025-12/2025-12-22"),
            ]
            for folder in folders {
                #expect(throws: expected) { try f.store.children(of: folder) }
                #expect(try f.store.isContainer(folder))
                #expect(f.store.watchableURL(for: folder) == f.bridgeStateURL)

                let enumerator = FileProviderEnumerator(scope: .container(folder), store: f.store, snapshotStore: MappedFilesSnapshotStore())
                let listing = Self.items(of: enumerator)
                #expect(listing.items.isEmpty)
                #expect(listing.error == error)
                #expect(Self.changes(of: enumerator, from: Data("old".utf8)).error == error)
                #expect(Self.anchor(of: enumerator) == nil)
            }
            for item in ["convdir:2025-12", "convpkg:2025-12/2025-12-22/a.fdconv", "cmodel:m1.fdmodel", "smodel:s1.fdmm"].map({ NSFileProviderItemIdentifier($0) }) {
                #expect(throws: expected) { try f.store.entry(for: item) }
                let document = FileProviderEnumerator(scope: .document(item), store: f.store, snapshotStore: MappedFilesSnapshotStore())
                #expect(Self.items(of: document).error == error)
            }

            // The folders themselves stay, without a made-up count.
            let root = try f.store.children(of: .rootContainer)
            for kind in [MappedRootKind.conversations, .cloudModels, .subscriptionModels] {
                let listed = try #require(root.first { $0.identifier == kind.rawValue })
                #expect(listed.childCount == nil)
                #expect(try f.store.entry(for: kind.itemIdentifier).childCount == nil)
            }
            #expect(try f.store.children(of: MappedRootKind.localModels.itemIdentifier).isEmpty)
            #expect(f.store.workingSet().unlisted == [.virtualRoot(.conversations), .virtualRoot(.cloudModels), .virtualRoot(.subscriptionModels)])
        }

        @Test(arguments: [true, false])
        func `without a published state one conversation or model in LocalData is enough to use it`(isModel: Bool) throws {
            let f = try Fixture()
            defer { f.cleanup() }
            if isModel {
                _ = try f.writeCloudModelPlist(in: f.localDataURL, objectId: "m1", name: "M1")
            } else {
                _ = try f.createConversationPackage(in: f.localDataURL, id: "11111111-1111-4111-8111-111111111111", creationMs: 1_766_400_000_000)
            }
            #expect(try f.store.children(of: MappedRootKind.cloudModels.itemIdentifier).map(\.name) == (isModel ? ["M1.fdmodel"] : []))
            #expect(try f.store.children(of: MappedRootKind.conversations.itemIdentifier).map(\.name) == (isModel ? [] : ["2025-12"]))
        }

        @Test
        func `a folder that is there but cannot be listed is told with its cause and a missing one is empty`() throws {
            let f = try Fixture()
            let models = f.localDataURL.appendingPathComponent("Models", isDirectory: true)
            let day = f.localDataURL.appendingPathComponent("Conversations/2025-12/2025-12-22", isDirectory: true)
            func setMode(_ mode: Int) throws {
                for url in [models, day] { try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path) }
            }
            defer {
                try? setMode(0o755)
                f.cleanup()
            }
            try f.writeActiveArea(kind: "local")
            #expect(try f.store.children(of: MappedRootKind.conversations.itemIdentifier).isEmpty)
            #expect(try f.store.children(of: MappedRootKind.cloudModels.itemIdentifier).isEmpty)
            #expect(try f.store.entry(for: MappedRootKind.cloudModels.itemIdentifier).childCount == 0)

            _ = try f.createConversationPackage(in: f.localDataURL, id: "11111111-1111-4111-8111-111111111111", creationMs: 1_766_400_000_000)
            _ = try f.writeCloudModelPlist(in: f.localDataURL, objectId: "m1", name: "M1")
            try setMode(0)
            let reason = FilesReason.dataUnreadable(FilesErrorCause(domain: NSCocoaErrorDomain, code: CocoaError.fileReadNoPermission.rawValue))
            for folder in [MappedRootKind.cloudModels.itemIdentifier, NSFileProviderItemIdentifier("convdir:2025-12/2025-12-22")] {
                #expect(throws: MappedFileProviderError.unavailable(reason)) { try f.store.children(of: folder) }
                #expect(try f.store.entry(for: folder).childCount == nil)
            }
            // What can be listed is listed.
            #expect(try f.store.children(of: MappedRootKind.conversations.itemIdentifier).map(\.name) == ["2025-12"])
            #expect(f.store.workingSet().unlisted.map(\.rawIdentifier) == [MappedRootKind.cloudModels.rawValue, "convdir:2025-12/2025-12-22"])

            try setMode(0o755)
            #expect(try f.store.children(of: MappedRootKind.cloudModels.itemIdentifier).map(\.name) == ["M1.fdmodel"])

            // Without the deletion markers, a deleted model would show up again.
            f.folderListErrors.withLock { $0["Deleted"] = CocoaError(.fileReadNoPermission) as NSError }
            try FileManager.default.createDirectory(at: f.localDataURL.appendingPathComponent("Deleted"), withIntermediateDirectories: true)
            #expect(throws: MappedFileProviderError.unavailable(reason)) { try f.store.children(of: MappedRootKind.cloudModels.itemIdentifier) }
        }

        @Test
        func `an anchor from when not everything could be listed hides no delete later`() throws {
            let f = try Fixture()
            defer { f.cleanup() }
            try f.writeActiveArea(kind: "local")
            _ = try f.createConversationPackage(in: f.localDataURL, id: "11111111-1111-4111-8111-111111111111", creationMs: 1_766_400_000_000)
            let model = try f.writeCloudModelPlist(in: f.localDataURL, objectId: "m1", name: "M1")
            f.folderListErrors.withLock { $0["Models"] = CocoaError(.fileReadNoPermission) as NSError }
            let enumerator = FileProviderEnumerator(scope: .workingSet, store: f.store, snapshotStore: MappedFilesSnapshotStore())
            let partial = try #require(Self.anchor(of: enumerator))
            f.folderListErrors.withLock { $0 = [:] }
            try FileManager.default.removeItem(at: model)
            // Everything is asked for again, so what Files has of the model goes.
            let changes = Self.changes(of: enumerator, from: partial)
            #expect((changes.error as? NSFileProviderError)?.code == .syncAnchorExpired)
            #expect(try Self.anchor(of: enumerator) != partial)
        }

        @Test
        func `local models that cannot be listed are told and never reported as deleted`() throws {
            let f = try Fixture()
            let folder = f.localModelsURL.appendingPathComponent("Qwen", isDirectory: true)
            func setMode(_ mode: Int) throws {
                try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: f.localModelsURL.path)
            }
            defer {
                try? setMode(0o755)
                f.cleanup()
            }
            try f.writeActiveArea(kind: "local")
            let root = MappedRootKind.localModels.itemIdentifier
            #expect(try f.store.children(of: root).isEmpty)
            #expect(try f.store.entry(for: root).childCount == 0)

            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("{}".utf8).write(to: folder.appendingPathComponent("config.json"))
            let enumerator = FileProviderEnumerator(scope: .workingSet, store: f.store, snapshotStore: MappedFilesSnapshotStore())
            #expect(Set(f.store.workingSet().entries.map(\.name)).isSuperset(of: ["Qwen", "config.json"]))
            let start = try #require(Self.anchor(of: enumerator))

            try setMode(0)
            let reason = FilesReason.dataUnreadable(FilesErrorCause(domain: NSCocoaErrorDomain, code: CocoaError.fileReadNoPermission.rawValue))
            #expect(throws: MappedFileProviderError.unavailable(reason)) { try f.store.children(of: root) }
            #expect(try f.store.entry(for: root).childCount == nil)
            #expect(f.store.workingSet().unlisted == [.virtualRoot(.localModels)])
            #expect(Self.changes(of: enumerator, from: start).deleted.isEmpty)
        }

        @Test
        func `the working set reports nothing as deleted while the data area is unavailable`() throws {
            let f = try Fixture()
            defer { f.cleanup() }
            let area = f.copyURL
            try f.publishCopy()
            let (package, rel) = try f.createConversationPackage(in: area, id: "11111111-1111-4111-8111-111111111111", creationMs: 1_766_400_000_000, title: "Chat")
            _ = try f.writeCloudModelPlist(in: area, objectId: "m1", name: "M1")
            try f.writeActiveArea(kind: "icloud")

            let enumerator = FileProviderEnumerator(scope: .workingSet, store: f.store, snapshotStore: MappedFilesSnapshotStore())
            let before = Set(Self.items(of: enumerator).items.map(\.itemIdentifier.rawValue))
            #expect(before.isSuperset(of: ["convpkg:\(rel)", "cmodel:m1.fdmodel", "convdir:2025-12", "convdir:2025-12/2025-12-22"]))
            let start = try #require(Self.anchor(of: enumerator))

            try f.publishCopy(isComplete: false)
            let away = Self.changes(of: enumerator, from: start)
            #expect(away.error == nil && away.deleted.isEmpty)
            #expect(Set(away.updated.map(\.itemIdentifier.rawValue)) == [
                MappedRootKind.conversations.rawValue,
                MappedRootKind.cloudModels.rawValue,
                MappedRootKind.subscriptionModels.rawValue,
            ])
            let awayAnchor = try #require(away.anchor)
            // Nothing new the next time: no loop.
            let again = Self.changes(of: enumerator, from: awayAnchor)
            #expect(again.anchor == awayAnchor && again.updated.isEmpty && again.deleted.isEmpty && again.error == nil)
            #expect(Self.items(of: enumerator).error == nil)

            // The extension was started again meanwhile and no longer knows the anchor. What can be listed arrives anyway.
            try Data("new".utf8).write(to: f.sharedFolderURL.appendingPathComponent("new.txt"))
            let restarted = FileProviderEnumerator(scope: .workingSet, store: f.makeStore(), snapshotStore: MappedFilesSnapshotStore())
            let unknown = Self.changes(of: restarted, from: awayAnchor)
            #expect(unknown.anchor == awayAnchor && unknown.deleted.isEmpty && unknown.error == nil)
            #expect(unknown.updated.contains { $0.filename == "new.txt" })

            // Back, with the conversation deleted meanwhile.
            try FileManager.default.removeItem(at: package)
            try f.publishCopy()
            let back = Self.changes(of: enumerator, from: awayAnchor)
            #expect(back.error == nil)
            #expect(back.deleted.map(\.rawValue) == ["convpkg:\(rel)"])
            #expect(back.updated.contains { $0.itemIdentifier == MappedRootKind.cloudModels.itemIdentifier && $0.childItemCount == 1 })
            #expect(Self.changes(of: restarted, from: awayAnchor).error?.code == NSFileProviderError.syncAnchorExpired.rawValue)
        }

        @Test
        func `an open folder refreshes when FlowDown publishes its data`() async throws {
            let f = try Fixture()
            defer { f.cleanup() }
            _ = try f.writeCloudModelPlist(in: f.localDataURL, objectId: "m1", name: "M1")
            try f.writeActiveArea(kind: "icloud")

            let signals = OSAllocatedUnfairLock(initialState: 0)
            let enumerator = FileProviderEnumerator(
                scope: .container(MappedRootKind.cloudModels.itemIdentifier), store: f.store, snapshotStore: MappedFilesSnapshotStore(),
                onChange: { signals.withLock { $0 += 1 } },
            )
            defer { enumerator.invalidate() }
            #expect(Self.items(of: enumerator).error != nil)

            try f.writeActiveArea(kind: "local")
            #expect(await ModelTest.eventually(deadline: .seconds(5)) { signals.withLock { $0 } > 0 })
            let listing = Self.items(of: enumerator)
            #expect(listing.error == nil)
            #expect(listing.items.map(\.filename) == ["M1.fdmodel"])

            // From now on the folder of models is watched.
            let seen = signals.withLock { $0 }
            _ = try f.writeCloudModelPlist(in: f.localDataURL, objectId: "m2", name: "M2")
            #expect(await ModelTest.eventually(deadline: .seconds(5)) { signals.withLock { $0 } > seen })
            #expect(Self.items(of: enumerator).items.map(\.filename) == ["M1.fdmodel", "M2.fdmodel"])
        }

        @Test
        func `the folder of models is watched as soon as the copy is whole`() async throws {
            let f = try Fixture()
            defer { f.cleanup() }
            let area = f.copyURL
            _ = try f.writeCloudModelPlist(in: area, objectId: "m1", name: "M1")
            try f.publishCopy(isComplete: false)
            try f.writeActiveArea(kind: "icloud")
            let signals = OSAllocatedUnfairLock(initialState: 0)
            let enumerator = FileProviderEnumerator(
                scope: .container(MappedRootKind.cloudModels.itemIdentifier), store: f.store, snapshotStore: MappedFilesSnapshotStore(),
                onChange: { signals.withLock { $0 += 1 } },
            )
            defer { enumerator.invalidate() }
            #expect(Self.items(of: enumerator).error != nil)

            // FlowDown's published state did not change.
            try f.publishCopy()
            #expect(Self.items(of: enumerator).items.map(\.filename) == ["M1.fdmodel"])
            _ = try f.writeCloudModelPlist(in: area, objectId: "m2", name: "M2")
            #expect(await ModelTest.eventually(deadline: .seconds(5)) { signals.withLock { $0 } > 0 })
        }

        // MARK: - 14. Model Files That Still Hold a Key, Are Damaged or Cannot Be Read

        private static func mirroredBytes(_ f: Fixture) throws -> [Data] {
            guard let enumerator = FileManager.default.enumerator(at: f.mirrorRootURL, includingPropertiesForKeys: [.isRegularFileKey]) else { return [] }
            return try enumerator.compactMap { $0 as? URL }
                .filter { try $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true }
                .map { try Data(contentsOf: $0) }
        }

        private static func expectNoCanary(_ f: Fixture, _ comment: Comment) throws {
            for data in try mirroredBytes(f) {
                #expect(data.range(of: Data("canary".utf8)) == nil, comment)
            }
        }

        @Test(arguments: [false, true])
        func `model files that still hold a key are handed out without it and never written`(isJSON: Bool) throws {
            let f = try Fixture()
            defer { f.cleanup() }
            try f.writeActiveArea(kind: "local")
            let files: [URL] = try [
                f.writeCloudModelPlist(in: f.localDataURL, objectId: "key-token", name: "Token", token: "canary-token"),
                f.writeCloudModelPlist(in: f.localDataURL, objectId: "key-headers", name: "Headers", headers: ["Authorization": "Bearer canary"]),
                f.writeCloudModelPlist(in: f.localDataURL, objectId: "key-userinfo", name: "Userinfo", endpoint: "https://user:canary@api.example.com/v1"),
                f.writeCloudModelPlist(in: f.localDataURL, objectId: "key-query", name: "Query", endpoint: "https://api.example.com/v1?api_key=canary"),
                f.writeCloudModelPlist(in: f.localDataURL, objectId: "key-list", name: "List", modelListEndpoint: "https://canary@api.example.com/models?token=canary"),
                f.writeCloudModelPlist(in: f.localDataURL, objectId: "key-body", name: "Body", bodyFields: #"{"max_tokens":9,"nested":{"secret":"canary"}}"#),
            ]
            if isJSON {
                for url in files {
                    try JSONEncoder().encode(CloudModelFile.decode(from: Data(contentsOf: url))).write(to: url, options: .atomic)
                }
            }
            let listed = try f.store.children(of: MappedRootKind.cloudModels.itemIdentifier)
            #expect(Set(listed.map(\.name)) == ["Token.fdmodel", "Headers.fdmodel", "Userinfo.fdmodel", "Query.fdmodel", "List.fdmodel", "Body.fdmodel"])

            for url in files {
                let original = try Data(contentsOf: url)
                let item = try #require(listed.first { $0.identifier == "cmodel:\(url.lastPathComponent)" })
                #expect(item.capabilities == [.allowsReading, .allowsDeleting])

                let mirror = try #require(f.store.urlForItem(withPersistentIdentifier: item.itemIdentifier))
                try f.store.startProvidingItem(at: mirror)
                let handedOut = try Data(contentsOf: mirror)
                #expect(!CloudModelSecretSanitizer.hasPlaintextSecrets(in: handedOut))
                #expect(Int64(handedOut.count) == item.size)
                #expect(try CloudModelFile.decode(from: handedOut).model_identifier == "gpt-test")
                try Self.expectNoCanary(f, "\(item.name)")

                // Writing the copy back, renaming, or importing it would lose the key.
                let refused = MappedFileProviderError.unavailable(.modelKeepsKey)
                #expect(throws: refused) { try f.store.itemChanged(at: mirror) }
                #expect(throws: refused) { try f.store.renameItem(withIdentifier: item.itemIdentifier, toName: "Other.fdmodel") }
                let copy = f.tempRoot.appendingPathComponent("copy.fdmodel")
                try handedOut.write(to: copy, options: .atomic)
                #expect(throws: refused) { try f.store.importDocument(at: copy, toParentItemIdentifier: MappedRootKind.cloudModels.itemIdentifier) }
                #expect(try Data(contentsOf: url) == original)
            }

            // FlowDown saved the model again: its key is in the Keychain now, and the item is like any other.
            let url = files[0]
            let before = try f.store.entry(for: NSFileProviderItemIdentifier("cmodel:key-token.fdmodel"))
            let modified = try #require(try url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
            let decoded = try isJSON ? JSONDecoder().decode(CloudModelFile.self, from: Data(contentsOf: url)) : CloudModelFile.decode(from: Data(contentsOf: url))
            try CloudModelSecretSanitizer.sanitize(decoded, isInAppEdit: true).file.encode().write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
            let after = try f.store.entry(for: NSFileProviderItemIdentifier("cmodel:key-token.fdmodel"))
            #expect(after.capabilities == [.allowsReading, .allowsWriting, .allowsRenaming, .allowsDeleting])
            #expect(after.version != before.version && after.metadataVersion != before.metadataVersion)

            _ = try f.store.deleteItem(withIdentifier: NSFileProviderItemIdentifier("cmodel:key-body.fdmodel"))
            #expect(!FileManager.default.fileExists(atPath: files[5].path))
        }

        @Test
        func `a key that is also somewhere else in a model file never gets out`() throws {
            let f = try Fixture()
            defer { f.cleanup() }
            try f.writeActiveArea(kind: "local")
            let key = "canary-0123456789"
            let area = f.localDataURL
            _ = try f.writeCloudModelPlist(in: area, objectId: "comment", name: "Comment", token: key, comment: "The key is \(key).")
            _ = try f.writeCloudModelPlist(in: area, objectId: "name", name: "Model \(key)", token: key)
            _ = try f.writeCloudModelPlist(in: area, objectId: "identifier", name: "", token: key, modelIdentifier: "gpt-\(key)")
            _ = try f.writeCloudModelPlist(in: area, objectId: "path", name: "Path", endpoint: "https://api.example.com/\(key)/v1", token: key)
            _ = try f.writeCloudModelPlist(in: area, objectId: "escaped", name: "Escaped", endpoint: "https://api.example.com/canary%2D0123456789/v1", token: key)
            _ = try f.writeCloudModelPlist(in: area, objectId: "body", name: "Body", token: key, bodyFields: #"{"user":{"note":["use \#(key) here"]}}"#)
            _ = try f.writeCloudModelPlist(in: area, objectId: "unicode", name: "Unicode", token: key, bodyFields: #"{"note":"use \u0063anary-0123456789"}"#)
            _ = try f.writeCloudModelPlist(in: area, objectId: "bearer", name: "Bearer", headers: ["Authorization": "Bearer \(key)"], comment: key)
            _ = try f.writeCloudModelPlist(in: area, objectId: "header", name: "Header", headers: ["X-Custom": key], comment: key)
            _ = try f.writeCloudModelPlist(in: area, objectId: "userinfo", name: "Userinfo", endpoint: "https://user:canary%2D0123456789@api.example.com/v1", comment: key)
            _ = try f.writeCloudModelPlist(in: area, objectId: "query", name: "Query", modelListEndpoint: "https://api.example.com/models?api_key=\(key)", comment: key)
            _ = try f.writeCloudModelPlist(in: area, objectId: "nested", name: "Nested", bodyFields: #"{"a":{"secret":"\#(key)"}}"#, comment: key)
            let models = area.appendingPathComponent("Models", isDirectory: true)
            try Data(#"{"objectId":"stray","name":"\#(key)","extra":[{"api_key":"\#(key)"}]}"#.utf8).write(to: models.appendingPathComponent("stray.fdmodel"))
            // The key and the name are both in a file FlowDown cannot clean.
            _ = try f.writeCloudModelPlist(in: area, objectId: "broken", name: key, token: key, bodyFields: "{")

            let listed = try f.store.children(of: MappedRootKind.cloudModels.itemIdentifier)
            #expect(Set(listed.map(\.name)) == Set([
                "Comment", "name", "identifier", "Path", "Escaped", "Body", "Unicode", "Bearer", "Header", "Userinfo", "Query", "Nested", "stray", "broken",
            ].map { "\($0).fdmodel" }))
            for item in listed {
                #expect(item.capabilities == [.allowsReading, .allowsDeleting])
                let mirror = try #require(f.store.urlForItem(withPersistentIdentifier: item.itemIdentifier))
                #expect(throws: MappedFileProviderError.unavailable(.modelKeepsKey), "\(item.name)") { try f.store.startProvidingItem(at: mirror) }
            }
            #expect(try Self.mirroredBytes(f).allSatisfy { $0.range(of: Data("0123456789".utf8)) == nil })
        }

        @Test
        func `a model file is clean when only a placeholder or the server's address comes up again`() throws {
            let f = try Fixture()
            defer { f.cleanup() }
            try f.writeActiveArea(kind: "local")
            let area = f.localDataURL
            _ = try f.writeCloudModelPlist(in: area, objectId: "none", name: "None", token: "none", comment: "none needed")
            _ = try f.writeCloudModelPlist(in: area, objectId: "referer", name: "Referer", token: "canary-0123456789", headers: ["Referer": "https://api.example.com/", "Host": "API.example.com"])
            _ = try f.writeCloudModelPlist(in: area, objectId: "default", name: "FlowDown https://flowdown.ai/", headers: CloudModel.defaultHeaders)
            let models = area.appendingPathComponent("Models", isDirectory: true)
            try Data(#"{"objectId":"stray","name":"Stray","extra":{"deep":[{"api_key":"canary-0123456789"}]}}"#.utf8).write(to: models.appendingPathComponent("stray.fdmodel"))

            let listed = try f.store.children(of: MappedRootKind.cloudModels.itemIdentifier)
            #expect(listed.count == 4)
            for item in listed {
                let mirror = try #require(f.store.urlForItem(withPersistentIdentifier: item.itemIdentifier))
                try f.store.startProvidingItem(at: mirror)
                #expect(try CloudModelFile.decode(from: Data(contentsOf: mirror)).token.isEmpty)
            }
            try Self.expectNoCanary(f, "clean models")
        }

        @Test
        func `model files that cannot be handed out are listed and opening them tells why`() throws {
            let f = try Fixture()
            defer { f.cleanup() }
            try f.writeActiveArea(kind: "local", language: "en")
            _ = try f.writeCloudModelPlist(in: f.localDataURL, objectId: "keeps", name: "Keeps Key", bodyFields: #"{"api_key":"canary-in-broken-json"#)
            let models = f.localDataURL.appendingPathComponent("Models", isDirectory: true)
            try Data(#"{"objectId":"json","name":"Json Key","bodyFields":"{\"api_key\":\"canary"}"#.utf8).write(to: models.appendingPathComponent("json.fdmodel"))
            try Data("canary <<<not plist or json>>>".utf8).write(to: models.appendingPathComponent("damaged.fdmodel"))
            try Data().write(to: models.appendingPathComponent("empty.fdmodel"))
            _ = try f.writeCloudModelPlist(in: f.localDataURL, objectId: "unreadable", name: "Unreadable")
            f.modelReadErrors.withLock { $0["unreadable.fdmodel"] = CocoaError(.fileReadNoPermission) as NSError }
            _ = try f.writeCloudModelPlist(in: f.localDataURL, objectId: "gone", name: "Deleted")
            let deleted = f.localDataURL.appendingPathComponent("Deleted", isDirectory: true)
            try FileManager.default.createDirectory(at: deleted, withIntermediateDirectories: true)
            try Data().write(to: deleted.appendingPathComponent("gone.fdmodel"))

            let unreadable = FilesReason.modelUnreadable(FilesErrorCause(domain: NSCocoaErrorDomain, code: 257))
            let expected: [String: (name: String, reason: FilesReason)] = [
                "cmodel:keeps.fdmodel": ("Keeps Key.fdmodel", .modelKeepsKey),
                "cmodel:json.fdmodel": ("Json Key.fdmodel", .modelKeepsKey),
                "cmodel:damaged.fdmodel": ("damaged.fdmodel", .modelDamaged),
                "cmodel:empty.fdmodel": ("empty.fdmodel", .modelDamaged),
                "cmodel:unreadable.fdmodel": ("unreadable.fdmodel", unreadable),
            ]
            let listed = try f.store.children(of: MappedRootKind.cloudModels.itemIdentifier)
            #expect(Set(listed.map(\.identifier)) == Set(expected.keys))
            for item in listed {
                let (name, reason) = try #require(expected[item.identifier])
                #expect(item.name == name)
                #expect(item.capabilities == [.allowsReading, .allowsDeleting])
                #expect(item.modificationDate != nil && (item.size > 0) == (item.identifier != "cmodel:empty.fdmodel"))
                let mirror = try #require(f.store.urlForItem(withPersistentIdentifier: item.itemIdentifier))
                // An earlier copy must not stay behind.
                try FileManager.default.createDirectory(at: mirror.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data("earlier copy".utf8).write(to: mirror)
                #expect(throws: MappedFileProviderError.unavailable(reason)) { try f.store.startProvidingItem(at: mirror) }
                #expect(!FileManager.default.fileExists(atPath: mirror.path))
                #expect(throws: MappedFileProviderError.unavailable(reason)) {
                    try f.store.renameItem(withIdentifier: item.itemIdentifier, toName: "Other.fdmodel")
                }
            }
            try Self.expectNoCanary(f, "refused models")
            let error = FileProviderEnumerator.fileProviderError(MappedFileProviderError.unavailable(.modelKeepsKey), store: f.store)
            #expect(error.localizedDescription == "This model file still contains a key. Open the model in FlowDown and save it again.")

            // A damaged file may hold the only copy of a key: nothing is imported over it.
            let elsewhere = f.tempRoot.appendingPathComponent("Elsewhere", isDirectory: true)
            let copy = try f.writeCloudModelPlist(in: elsewhere, objectId: "damaged", name: "Copy")
            let damaged = models.appendingPathComponent("damaged.fdmodel")
            let bytes = try Data(contentsOf: damaged)
            #expect(throws: MappedFileProviderError.unavailable(.modelDamaged)) {
                try f.store.importDocument(at: copy, toParentItemIdentifier: MappedRootKind.cloudModels.itemIdentifier)
            }
            #expect(try Data(contentsOf: damaged) == bytes)

            _ = try f.store.deleteItem(withIdentifier: NSFileProviderItemIdentifier("cmodel:damaged.fdmodel"))
            #expect(!FileManager.default.fileExists(atPath: models.appendingPathComponent("damaged.fdmodel").path))
        }

        // MARK: - 15. FlowDown's Copy of the Data in iCloud

        private static let firstId = "11111111-1111-4111-8111-111111111111"
        private static let creationMs: Int64 = 1_766_300_000_000

        /// A copy with one conversation and one model, and a source for imports.
        private func makeCopy(_ f: Fixture) throws -> (package: URL, rel: String, model: URL) {
            let (package, rel) = try f.createConversationPackage(
                in: f.copyURL, id: Self.firstId, creationMs: Self.creationMs, title: "Chat",
                messages: [("a1", nil, "one", Self.creationMs + 1)],
            )
            let model = try f.writeCloudModelPlist(in: f.copyURL, objectId: "m1", name: "M1")
            try f.writeActiveArea(kind: "icloud")
            try f.publishCopy()
            return (package, rel, model)
        }

        private func open(_ id: String, _ f: Fixture) throws -> URL {
            let mirror = try #require(f.store.urlForItem(withPersistentIdentifier: NSFileProviderItemIdentifier(id)))
            try f.store.startProvidingItem(at: mirror)
            return mirror
        }

        @Test
        func `every change to the copy is written down for FlowDown and shown at once`() throws {
            let f = try Fixture()
            defer { f.cleanup() }
            let (package, rel, model) = try makeCopy(f)
            let conversation = "convpkg:\(rel)"
            let nowMs = ConversationTimestamp.milliseconds(of: f.nowBox.withLock { $0 })

            // Edit
            let mirror = try open(conversation, f)
            let added = ConversationEntry(
                id: "a2", parentId: "a1", timestamp: ConversationTimestamp.string(milliseconds: nowMs - 5),
                body: .message(.user(PIUserMessage(content: .text("two"), timestamp: nowMs - 5))),
            )
            let jsonl = ConversationPackage.jsonlURL(package: mirror)
            try ConversationFileWriter.appending(added, to: Data(contentsOf: jsonl)).write(to: jsonl)
            try f.store.itemChanged(at: mirror)
            var request = try #require(f.requests.all().last)
            #expect(request.action == .editConversation && request.path == rel && request.areaId == "area-1" && request.conversationId == Self.firstId)
            #expect(try FilesConversationChange.contents(ofPackage: f.requests.payloadURL(of: request)).contents.lines.contains { $0.id == "a2" })
            #expect(try FilesConversationChange.contents(ofPackage: package).contents.lines.contains { $0.id == "a2" })

            // Rename
            #expect(try f.store.renameItem(withIdentifier: NSFileProviderItemIdentifier(conversation), toName: "Other.fdconv").entry.name == "Other.fdconv")
            request = try #require(f.requests.all().last)
            #expect(request.action == .renameConversation && request.name == "Other" && request.createdMs >= nowMs)
            let renamed = try FilesConversationChange.contents(ofPackage: package).contents
            #expect(ConversationInfo(contents: renamed).title == "Other")
            // The very record FlowDown will write, so the two never add up to two.
            #expect(renamed.lines.contains { $0.id == request.entryId })

            // Models: rename, edit
            let modelId = NSFileProviderItemIdentifier("cmodel:m1.fdmodel")
            #expect(try f.store.renameItem(withIdentifier: modelId, toName: "Better.fdmodel").entry.name == "Better.fdmodel")
            request = try #require(f.requests.all().last)
            #expect(request.action == .renameModel && request.path == "m1.fdmodel" && request.name == "Better")
            let modelMirror = try open("cmodel:m1.fdmodel", f)
            var file = try CloudModelFile.decode(from: Data(contentsOf: modelMirror))
            file.comment = "edited"
            try file.encode().write(to: modelMirror)
            try f.store.itemChanged(at: modelMirror)
            request = try #require(f.requests.all().last)
            #expect(request.action == .editModel)
            for url in try [model, f.requests.payloadURL(of: request)] {
                let written = try CloudModelFile.decode(from: Data(contentsOf: url))
                #expect(written.comment == "edited" && written.name == "Better" && written.modifiedMs == request.createdMs)
            }

            // Deletes hide the item, and stay hidden if FlowDown's copy of it comes back before it knows.
            _ = try f.store.deleteItem(withIdentifier: NSFileProviderItemIdentifier(conversation))
            _ = try f.store.deleteItem(withIdentifier: modelId)
            #expect(f.requests.all().suffix(2).map(\.action) == [.deleteConversation, .deleteModel])
            #expect(!FileManager.default.fileExists(atPath: package.path) && !FileManager.default.fileExists(atPath: model.path))
            _ = try f.createConversationPackage(in: f.copyURL, id: Self.firstId, creationMs: Self.creationMs)
            _ = try f.writeCloudModelPlist(in: f.copyURL, objectId: "m1", name: "M1")
            #expect(try f.store.children(of: MappedItemID.conversationPackage(rel).parent.itemIdentifier).isEmpty)
            #expect(try f.store.children(of: MappedRootKind.cloudModels.itemIdentifier).isEmpty)
            #expect(try f.store.entry(for: MappedItemID.conversationPackage(rel).parent.itemIdentifier).childCount == 0)

            // Imports
            let elsewhere = f.tempRoot.appendingPathComponent("Elsewhere", isDirectory: true)
            let (source, sourceRel) = try f.createConversationPackage(
                in: elsewhere, id: "22222222-2222-4222-8222-222222222222", creationMs: Self.creationMs, title: "Brought", attachments: ["p.png": Data("p".utf8)],
            )
            let imported = try f.store.importDocument(at: source, toParentItemIdentifier: MappedRootKind.conversations.itemIdentifier)
            #expect(imported.entry.name == "Brought.fdconv" && imported.entry.identifier == "convpkg:\(sourceRel)")
            request = try #require(f.requests.all().last)
            #expect(request.action == .importConversation && request.path == sourceRel)
            let payload = f.requests.payloadURL(of: request)
            #expect(try ConversationPackage.read(package: payload).attachments["p.png"] == Data("p".utf8))
            let modelSource = try f.writeCloudModelPlist(in: elsewhere, objectId: "m2", name: "M2")
            #expect(try f.store.importDocument(at: modelSource, toParentItemIdentifier: MappedRootKind.cloudModels.itemIdentifier).entry.name == "M2.fdmodel")
            #expect(f.requests.all().last?.action == .importModel)

            // In the order they were made, though the clock stood still.
            let orders = f.requests.all().map(\.order)
            #expect(orders.count == 8 && zip(orders, orders.dropFirst()).allSatisfy { $0 < $1 })
        }

        @Test
        func `a change that cannot be made writes nothing down`() throws {
            let f = try Fixture()
            defer { f.cleanup() }
            let (package, rel, model) = try makeCopy(f)
            let before = try (Data(contentsOf: ConversationPackage.jsonlURL(package: package)), Data(contentsOf: model))

            let mirror = try open("cmodel:m1.fdmodel", f)
            var file = try CloudModelFile.decode(from: Data(contentsOf: mirror))
            file.token = "canary-key"
            try file.encode().write(to: mirror)
            #expect(throws: MappedFileProviderError.plaintextSecretsRejected) { try f.store.itemChanged(at: mirror) }
            let elsewhere = f.tempRoot.appendingPathComponent("Elsewhere", isDirectory: true)
            let source = try f.writeCloudModelPlist(in: elsewhere, objectId: "m2", name: "M2", token: "canary-key")
            #expect(throws: MappedFileProviderError.plaintextSecretsRejected) {
                try f.store.importDocument(at: source, toParentItemIdentifier: MappedRootKind.cloudModels.itemIdentifier)
            }

            let conversation = try open("convpkg:\(rel)", f)
            try Data("{broken".utf8).write(to: ConversationPackage.jsonlURL(package: conversation))
            #expect(throws: MappedFileProviderError.self) { try f.store.itemChanged(at: conversation) }
            #expect(throws: SharedFilesError.self) { try f.store.renameItem(withIdentifier: NSFileProviderItemIdentifier("convpkg:\(rel)"), toName: " .fdconv") }

            #expect(f.requests.all().isEmpty)
            #expect(try Data(contentsOf: ConversationPackage.jsonlURL(package: package)) == before.0)
            #expect(try Data(contentsOf: model) == before.1)
        }

        @Test
        func `what could not be copied is listed and opening it tells why`() throws {
            let f = try Fixture()
            defer { f.cleanup() }
            let (_, rel, _) = try makeCopy(f)
            let day = (rel as NSString).deletingLastPathComponent
            let lost = "\(day)/00-00-01-aaaaaaaa.fdconv"
            try Data().write(to: FilesCopy.placeholderURL(for: f.copyURL.appendingPathComponent("Conversations/\(lost)", isDirectory: true)))
            try f.publishCopy { state in
                state.unreadableConversations[lost] = .init(errorDomain: NSPOSIXErrorDomain, errorCode: Int(EACCES))
                state.refusedModels = [
                    "keeps.fdmodel": .init(reason: .keepsKey, name: "Keeps Key"),
                    "damaged.fdmodel": .init(reason: .damaged),
                    "locked.fdmodel": .init(reason: .unreadable, errorDomain: NSPOSIXErrorDomain, errorCode: Int(EACCES)),
                ]
            }
            let cause = FilesErrorCause(domain: NSPOSIXErrorDomain, code: Int(EACCES))

            let conversations = try f.store.children(of: NSFileProviderItemIdentifier("convdir:\(day)"))
            #expect(Set(conversations.map(\.identifier)) == ["convpkg:\(rel)", "convpkg:\(lost)", "convfold:\(rel)", "convfold:\(lost)"])
            // Not as something iCloud still has to bring.
            #expect(conversations.allSatisfy { $0.isDirectory || $0.isDownloaded == true })
            #expect(throws: MappedFileProviderError.unavailable(.dataUnreadable(cause))) { try open("convpkg:\(lost)", f) }

            let models = try f.store.children(of: MappedRootKind.cloudModels.itemIdentifier)
            #expect(Set(models.map(\.name)) == ["M1.fdmodel", "Keeps Key.fdmodel", "damaged.fdmodel", "locked.fdmodel"])
            let reasons: [String: FilesReason] = ["keeps": .modelKeepsKey, "damaged": .modelDamaged, "locked": .modelUnreadable(cause)]
            for (id, reason) in reasons {
                #expect(models.first { $0.identifier == "cmodel:\(id).fdmodel" }?.capabilities == [.allowsReading, .allowsDeleting])
                #expect(throws: MappedFileProviderError.unavailable(reason)) { try open("cmodel:\(id).fdmodel", f) }
            }
            _ = try f.store.deleteItem(withIdentifier: NSFileProviderItemIdentifier("cmodel:damaged.fdmodel"))
            #expect(f.requests.all().map(\.action) == [.deleteModel])
            #expect(try f.store.children(of: MappedRootKind.cloudModels.itemIdentifier).count == 3)
        }

        @Test
        func `something not downloaded can be renamed and deleted before it is here`() throws {
            let f = try Fixture()
            defer { f.cleanup() }
            let (package, rel, model) = try makeCopy(f)
            for url in [package, model] {
                try FileManager.default.removeItem(at: url)
                try Data().write(to: FilesCopy.placeholderURL(for: url))
            }
            let ids = ["convpkg:\(rel)", "cmodel:m1.fdmodel"].map { NSFileProviderItemIdentifier($0) }
            #expect(try f.store.renameItem(withIdentifier: ids[0], toName: "Later.fdconv").entry.name == "Later.fdconv")
            #expect(try f.store.renameItem(withIdentifier: ids[1], toName: "Later.fdmodel").entry.name == "Later.fdmodel")
            for id in ids {
                #expect(try f.store.entry(for: id).isDownloaded == false)
                _ = try f.store.deleteItem(withIdentifier: id)
                #expect(throws: SharedFilesError.self) { try f.store.entry(for: id) }
            }
            #expect(f.requests.all().map(\.action) == [.renameConversation, .renameModel, .deleteConversation, .deleteModel])
        }

        // MARK: 16. Changes That Are Not Saved, Attachments, Dates and Many Conversations

        private func unsaved(_ f: Fixture) throws -> [URL] {
            let folder = f.bridgeStateURL.appendingPathComponent(FileProviderBridgeContract.unsavedFolderName)
            guard FileManager.default.fileExists(atPath: folder.path) else { return [] }
            return try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        }

        @Test
        func `a damaged change is told on the item and kept aside and never shown as saved`() throws {
            let f = try Fixture()
            defer { f.cleanup() }
            f.languageBox.withLock { $0 = "zh-Hans" }
            let (package, rel, _) = try makeCopy(f)
            let id = NSFileProviderItemIdentifier("convpkg:\(rel)")
            let real = try Data(contentsOf: ConversationPackage.jsonlURL(package: package))
            let mirror = try open(id.rawValue, f)
            let jsonl = ConversationPackage.jsonlURL(package: mirror)
            let versionBefore = try f.store.entry(for: id).metadataVersion
            try Data("{broken".utf8).write(to: jsonl)

            #expect(f.store.saveChange(at: mirror) == [MappedItemID.conversationPackage(rel).parent.itemIdentifier, id])
            let entry = try f.store.entry(for: id)
            #expect(entry.unsavedReason == "修改后的文件已损坏，因此未保存此次更改。")
            #expect(entry.metadataVersion != versionBefore)
            let item = FileProviderItem.make(entry: entry, rootName: "FlowDown") as? UnsavedFileProviderItem
            #expect(item?.isUploaded == false && item?.uploadingError?.localizedDescription == entry.unsavedReason)
            let kept = try unsaved(f)
            #expect(try kept.count == 1 && Data(contentsOf: ConversationPackage.jsonlURL(package: kept[0])) == Data("{broken".utf8))
            #expect(f.requests.all().isEmpty)

            // Opened again: what FlowDown has.
            try f.store.startProvidingItem(at: mirror)
            #expect(try Data(contentsOf: jsonl) == real)
            // A change that is saved takes the mark away.
            try ConversationFileWriter.appending(DataAreaFixtures.entry("a9", parent: "a1"), to: real).write(to: jsonl)
            _ = f.store.saveChange(at: mirror)
            #expect(try f.store.entry(for: id).unsavedReason == nil)
            #expect(f.requests.all().map(\.action) == [.editConversation])
        }

        @Test
        func `a change with a key is told and kept without the key`() throws {
            let f = try Fixture()
            defer { f.cleanup() }
            f.languageBox.withLock { $0 = "en" }
            _ = try makeCopy(f)
            let mirror = try open("cmodel:m1.fdmodel", f)
            var file = try CloudModelFile.decode(from: Data(contentsOf: mirror))
            file.token = "canary-key"
            file.comment = "my words"
            try file.encode().write(to: mirror)
            #expect(!f.store.saveChange(at: mirror).isEmpty)
            #expect(try f.store.entry(for: NSFileProviderItemIdentifier("cmodel:m1.fdmodel")).unsavedReason?.contains("contains a key") == true)
            let kept = try unsaved(f)
            let words = try CloudModelFile.decode(from: Data(contentsOf: #require(kept.first)))
            #expect(words.comment == "my words" && words.token.isEmpty)
            try f.store.startProvidingItem(at: mirror)
            #expect(try CloudModelFile.decode(from: Data(contentsOf: mirror)).comment != "my words")

            let error = FileProviderEnumerator.fileProviderError(MappedFileProviderError.plaintextSecretsRejected, store: f.store)
            #expect(error.localizedDescription == "This model file contains a key, so it wasn't saved. Remove the key, then enter it in FlowDown.")
        }

        /// The files of the App Group that have `text` in them.
        private func files(with text: String, _ f: Fixture) throws -> [String] {
            let all = FileManager.default.enumerator(at: f.tempRoot, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? []
            return try all.filter { !$0.hasDirectoryPath && $0.resolvingSymlinksInPath().isFileURL }
                .filter { try Data(contentsOf: $0).range(of: Data(text.utf8)) != nil }.map(\.lastPathComponent)
        }

        @Test
        func `a key in a refused model is nowhere in the shared folder, also while the copy is made`() throws {
            let f = try Fixture()
            defer { f.cleanup() }
            f.languageBox.withLock { $0 = "en" }
            _ = try makeCopy(f)
            let id = NSFileProviderItemIdentifier("cmodel:m1.fdmodel")
            let mirror = try open(id.rawValue, f)
            var file = try CloudModelFile.decode(from: Data(contentsOf: mirror))
            file.token = "canary-key"
            file.comment = "my words"
            try file.encode().write(to: mirror)
            try f.publishCopy(isComplete: false)
            #expect(!f.store.saveChange(at: mirror).isEmpty)
            #expect(try files(with: "canary", f) == [])
            // Without the key it is still there: aside, and in what is open.
            #expect(try files(with: "my words", f).count == 2)
            try f.publishCopy()
            #expect(try f.store.entry(for: id).unsavedReason?.contains("contains a key") == true)

            // A caller that knows nothing of keys.
            try file.encode().write(to: mirror)
            try FilesUnsavedFolder.keep(mirror, as: "m1.fdmodel", atMs: 1, stateFolder: f.bridgeStateURL)
            try FileManager.default.removeItem(at: mirror)
            #expect(try files(with: "canary", f) == [])
        }

        @Test
        func `a model file with a mistake in its format is not said to have a key, and is not left behind`() throws {
            let f = try Fixture()
            defer { f.cleanup() }
            f.languageBox.withLock { $0 = "en" }
            _ = try makeCopy(f)
            let id = NSFileProviderItemIdentifier("cmodel:m1.fdmodel")
            let mirror = try open(id.rawValue, f)
            let real = try Data(contentsOf: mirror)
            var badBody = try CloudModelFile.decode(from: real)
            badBody.bodyFields = "{broken"
            // Whether the first one has a key cannot be told, so its bytes stay nowhere.
            for data in try [Data("<plist>token canary-key".utf8), badBody.encode()] {
                try data.write(to: mirror)
                #expect(!f.store.saveChange(at: mirror).isEmpty)
                #expect(try f.store.entry(for: id).unsavedReason == "There is a mistake in the format of this model file, so the change wasn't saved.")
                #expect(try files(with: "canary", f) == [] && files(with: "{broken", f) == [])
                try f.store.startProvidingItem(at: mirror)
                #expect(try Data(contentsOf: mirror) == real)
            }
            #expect(try unsaved(f).isEmpty && f.requests.all().isEmpty)
        }

        @Test
        func `a change FlowDown cannot take now is told with its cause`() throws {
            let f = try Fixture()
            defer { f.cleanup() }
            let (_, rel, _) = try makeCopy(f)
            let mirror = try open("convpkg:\(rel)", f)
            try f.publishCopy(isComplete: false)
            #expect(!f.store.saveChange(at: mirror).isEmpty)
            try f.publishCopy()
            #expect(try f.store.entry(for: NSFileProviderItemIdentifier("convpkg:\(rel)")).unsavedReason != nil)
            #expect(try unsaved(f).count == 1)
        }

        @Test(arguments: ["en", "zh-Hans", "zh-Hant", "ja", "ko", "de", "fr", "es"])
        func `every reason has words in every language`(language: String) {
            let text = FilesText(language: language, bundle: Self.extensionBundle), english = FilesText(language: "en", bundle: Self.extensionBundle)
            func all(_ text: FilesText) -> [String] {
                [text.notDownloaded, text.unreadable, text.modelContainsKey, text.modelFormatWrong, text.changeDamaged, text.changeFailed]
            }
            #expect(text.localization == language)
            for (mine, theirs) in zip(all(text), all(english)) { #expect(!mine.isEmpty && (language == "en") == (mine == theirs), "\(mine)") }
            #expect((all(text) + [text.modelUnreadable, text.modelKeepsKey]).allSatisfy { !$0.contains("%") && !$0.contains("Domain") && !$0.contains("密鑰") })
        }

        @Test
        func `opening something that is not whole here says to open FlowDown`() throws {
            let f = try Fixture()
            defer { f.cleanup() }
            f.languageBox.withLock { $0 = "en" }
            let (package, rel, _) = try makeCopy(f)
            let id = NSFileProviderItemIdentifier("convpkg:\(rel)")
            #expect(try f.store.entry(for: id).isDownloaded == true)
            let attachments = package.appendingPathComponent("attachments", isDirectory: true)
            try FileManager.default.createDirectory(at: attachments, withIntermediateDirectories: true)
            let picture = attachments.appendingPathComponent("p.png")
            try Data().write(to: FilesCopy.placeholderURL(for: picture))

            #expect(try f.store.entry(for: id).isDownloaded == false)
            let mirror = try #require(f.store.urlForItem(withPersistentIdentifier: id))
            let error = try #require(#expect(throws: MappedFileProviderError.self) { try f.store.startProvidingItem(at: mirror) })
            let shown = FileProviderEnumerator.fileProviderError(error, store: f.store) as NSError
            #expect(shown.code == NSFileProviderError.serverUnreachable.rawValue)
            #expect(shown.localizedDescription == "This hasn't been downloaded from iCloud yet. Open it in FlowDown.")

            try FileManager.default.removeItem(at: FilesCopy.placeholderURL(for: picture))
            try Data("p".utf8).write(to: picture)
            #expect(try f.store.entry(for: id).isDownloaded == true)
            try f.store.startProvidingItem(at: mirror)
            #expect(FileManager.default.fileExists(atPath: mirror.appendingPathComponent("attachments/p.png").path))

            let rel2 = rel
            try f.publishCopy { $0.unreadableConversations[rel2] = .init(errorDomain: NSPOSIXErrorDomain, errorCode: Int(EACCES)) }
            #expect(try f.store.entry(for: id).capabilities == [.allowsReading, .allowsDeleting])
        }

        @Test
        func `a file that is open elsewhere moves along with a rename and can still be saved`() throws {
            let f = try Fixture()
            defer { f.cleanup() }
            let (_, rel, _) = try makeCopy(f)
            for (id, name) in [("convpkg:\(rel)", "New.fdconv"), ("cmodel:m1.fdmodel", "New.fdmodel")] {
                let mirror = try open(id, f)
                if id.hasPrefix("convpkg") {
                    let jsonl = ConversationPackage.jsonlURL(package: mirror)
                    try ConversationFileWriter.appending(DataAreaFixtures.entry("a7", parent: "a1"), to: Data(contentsOf: jsonl)).write(to: jsonl)
                }
                _ = try f.store.renameItem(withIdentifier: NSFileProviderItemIdentifier(id), toName: name)
                let moved = mirror.deletingLastPathComponent().appendingPathComponent(name)
                #expect(!FileManager.default.fileExists(atPath: mirror.path) && FileManager.default.fileExists(atPath: moved.path))
                #expect(f.store.urlForItem(withPersistentIdentifier: NSFileProviderItemIdentifier(id))?.lastPathComponent == name)
                #expect(f.store.persistentIdentifierForItem(at: moved)?.rawValue == id)
                #expect(!f.store.saveChange(at: moved).isEmpty)
                #expect(try f.store.entry(for: NSFileProviderItemIdentifier(id)).unsavedReason == nil)
            }
            let edit = try #require(f.requests.all().first { $0.action == .editConversation })
            #expect(try FilesConversationChange.contents(ofPackage: f.requests.payloadURL(of: edit)).contents.lines.contains { $0.id == "a7" })
        }

        @Test
        func `dates in the copy are those of the data and sorting by date uses them`() throws {
            let f = try Fixture()
            defer { f.cleanup() }
            let (_, rel, model) = try makeCopy(f)
            let day = MappedItemID.conversationPackage(rel).parent
            let entry = try f.store.entry(for: day.itemIdentifier)
            let parts = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: try #require(entry.modificationDate))
            #expect(entry.name == String(format: "%04d-%02d-%02d", parts.year!, parts.month!, parts.day!))
            #expect(try f.store.children(of: day.parent.itemIdentifier).first?.modificationDate == entry.modificationDate)
            let modified = try CloudModelFile.decode(from: Data(contentsOf: model)).modifiedMs
            let listed = try f.store.entry(for: NSFileProviderItemIdentifier("cmodel:m1.fdmodel"))
            #expect(listed.modificationDate.map(ConversationTimestamp.milliseconds(of:)) == modified)

            func item(_ name: String, _ seconds: TimeInterval) -> MappedFileProviderEntry {
                MappedFileProviderEntry(
                    identifier: name, parentIdentifier: "p", name: name, isDirectory: false, typeIdentifier: "public.data", size: 0,
                    creationDate: nil, modificationDate: Date(timeIntervalSince1970: seconds), childCount: nil, capabilities: [],
                )
            }
            #expect(MappedFilesPaging.sorted([item("a", 1), item("b", 3), item("c", 2)], by: .date).map(\.name) == ["b", "c", "a"])
        }

        @Test
        func `listing 2000 conversations`() throws {
            let f = try Fixture()
            defer { f.cleanup() }
            try f.writeActiveArea(kind: "icloud")
            try f.publishCopy()
            var titles: [String: TitleBridgeEntry] = [:]
            // Five a day over 400 days. One in fifty is not in the list of titles, as a damaged one.
            for index in 0 ..< 2000 {
                let id = UUID().uuidString.lowercased(), ms = Self.creationMs - Int64(index / 5) * 86_400_000 + Int64(index % 5) * 1000
                let (_, rel) = try f.createConversationPackage(in: f.copyURL, id: id, creationMs: ms, title: "Chat \(index)", messages: [("a", nil, String(repeating: "word ", count: 200), ms + 1)])
                if index % 50 != 0 { titles[rel] = TitleBridgeEntry(id: id, title: "Chat \(index)", creationMs: ms, modifiedMs: ms) }
            }
            try f.writeTitles(titles)
            let clock = ContinuousClock()
            var set = MappedWorkingSet()
            for name in ["first", "second", "third"] {
                let time = clock.measure { set = f.store.workingSet() }
                print("MEASURE working set, \(name): \(time), \(set.entries.count) entries")
            }
            #expect(set.unlisted.isEmpty && set.entries.count { $0.identifier.hasPrefix("convpkg:") } == 2000)
            let conversation = try #require(set.entries.first { $0.identifier.hasPrefix("convpkg:") })
            f.store.invalidateAreaCache()
            try print("MEASURE one day: \(clock.measure { _ = try f.store.children(of: conversation.parentItemIdentifier) })")
            try print("MEASURE Conversations: \(clock.measure { _ = try f.store.children(of: MappedRootKind.conversations.itemIdentifier) })")
            try print("MEASURE one item: \(clock.measure { _ = try f.store.entry(for: conversation.itemIdentifier) })")

            // A changed list of titles is read again.
            titles[String(conversation.identifier.dropFirst("convpkg:".count))] = TitleBridgeEntry(id: UUID().uuidString, title: "Changed", creationMs: 1, modifiedMs: 1)
            try f.writeTitles(titles)
            #expect(try f.store.entry(for: conversation.itemIdentifier).name == "Changed.fdconv")
        }

        @Test
        func `MappedItemID conversationUserFile round-trips nested paths and filenames containing fdconv`() {
            let pkg = "2025-12/2025-12-22/08-04-27-a1b2c3d4.fdconv"
            for subpath in [
                "notes.txt",
                "sub/dir/report.pdf",
                "backup.fdconv",
                "nested.fdconv/inside.fdconv/leaf.txt",
                "sub/conversation.jsonl",
                "a..b.txt",
            ] {
                let id = MappedItemID.conversationUserFile(package: pkg, subpath: subpath)
                let parsed = MappedItemID.parse(raw: id.rawIdentifier)
                #expect(parsed == id, "round-trip failed for \(subpath)")
                let expectedParent: MappedItemID = if let slash = subpath.lastIndex(of: "/") {
                    .conversationUserFile(package: pkg, subpath: String(subpath[..<slash]))
                } else {
                    .conversationFolder(pkg)
                }
                #expect(id.parent == expectedParent)
            }

            // Invalid conversationUserFile identifiers are rejected.
            for badRaw in [
                "convuser:\(pkg)/",
                "convuser:\(pkg)/conversation.jsonl",
                "convuser:\(pkg)/CONVERSATION.JSONL",
                "convuser:\(pkg)/Conversation.Jsonl/sub.txt",
                "convuser:\(pkg)/.hidden",
                "convuser:\(pkg)/sub/.hidden",
                "convuser:\(pkg)/../escape.txt",
                "convuser:\(pkg)/a//b.txt",
                "convuser:\(pkg)/sub/",
                "convuser:not-a-package/a.txt",
            ] {
                #expect(MappedItemID.parse(raw: badRaw) == nil, "should reject \(badRaw)")
            }
        }

        @Test
        func `conversation user file mirror recovers across cold restart, updates package size and stamp, and cleans up on delete`() throws {
            let f = try Fixture()
            defer { f.cleanup() }
            let (_, rel, _) = try makeCopy(f)
            let pkgURL = f.copyURL.appendingPathComponent("Conversations/\(rel)", isDirectory: true)
            let filesDir = ConversationPackage.filesURL(package: pkgURL)
            try FileManager.default.createDirectory(at: filesDir.appendingPathComponent("sub", isDirectory: true), withIntermediateDirectories: true)
            let payload = Data(repeating: 0x41, count: 4096)
            try payload.write(to: filesDir.appendingPathComponent("sub/data.bin"))

            // Package size includes files/ and updates when files/ has an undownloaded placeholder.
            let pkgID = MappedItemID.conversationPackage(rel).itemIdentifier
            let sizeWithFile = try f.store.entry(for: pkgID).size
            #expect(sizeWithFile >= 4096)
            #expect(try f.store.entry(for: pkgID).isDownloaded == true)

            // Cold-start recovery of convuser: URL without sidecars written.
            let userID = MappedItemID.conversationUserFile(package: rel, subpath: "sub/data.bin").itemIdentifier
            let mirrorURL = try #require(f.store.urlForItem(withPersistentIdentifier: userID))
            let fresh = MappedFileProviderStore(config: f.store.config)
            defer { fresh.unregisterLocalStateRegistrations() }
            #expect(fresh.persistentIdentifierForItem(at: mirrorURL) == userID)
            try f.store.startProvidingItem(at: mirrorURL)
            #expect(try Data(contentsOf: mirrorURL) == payload)

            // Undownloaded placeholder inside files/ marks package isDownloaded == false.
            let remotePlaceholder = FilesCopy.placeholderURL(for: filesDir.appendingPathComponent("sub/remote.pdf"))
            try Data().write(to: remotePlaceholder)
            #expect(try f.store.entry(for: pkgID).isDownloaded == false)
            try FileManager.default.removeItem(at: remotePlaceholder)

            // Deleting the conversation cleans up convuser mirror slots.
            _ = try f.store.deleteItem(withIdentifier: pkgID)
            #expect(!FileManager.default.fileExists(atPath: mirrorURL.path))
        }
    }

#endif
