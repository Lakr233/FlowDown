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
        // MARK: - Test Fixture Harness

        private final class Fixture: @unchecked Sendable {
            let tempRoot: URL
            let groupRoot: URL
            let sharedFolderURL: URL
            let mirrorRootURL: URL
            let localDataURL: URL
            let localModelsURL: URL
            let bridgeStateURL: URL
            let fakeICloudContainerURL: URL

            let darwinNotifyCount = OSAllocatedUnfairLock(initialState: 0)
            let downloadRequests = OSAllocatedUnfairLock(initialState: [URL]())
            let iCloudAvailable = OSAllocatedUnfairLock(initialState: true)
            let languageBox = OSAllocatedUnfairLock<String?>(initialState: "en")
            let nowBox = OSAllocatedUnfairLock<Date>(initialState: Date(timeIntervalSince1970: 1_766_400_000)) // 2025-12-22
            let downloadHook = OSAllocatedUnfairLock<(@Sendable (URL) throws -> Void)?>(initialState: nil)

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
                fakeICloudContainerURL = tempRoot.appendingPathComponent("FakeICloud", isDirectory: true)

                _ = try SharedFiles.prepareFolder(at: sharedFolderURL)
                try fm.createDirectory(at: localDataURL, withIntermediateDirectories: true)
                try fm.createDirectory(at: bridgeStateURL, withIntermediateDirectories: true)
                try fm.createDirectory(at: fakeICloudContainerURL, withIntermediateDirectories: true)

                store = makeStore()
            }

            func makeStore() -> MappedFileProviderStore {
                let containerURL = fakeICloudContainerURL
                let availableBox = iCloudAvailable
                let notifyBox = darwinNotifyCount
                let dlReqBox = downloadRequests
                let dlHookBox = downloadHook
                let langBox = languageBox
                let clockBox = nowBox

                let config = MappedFileProviderConfig(
                    sharedFolderURL: sharedFolderURL,
                    mirrorRootURL: mirrorRootURL,
                    localDataURL: localDataURL,
                    localModelsURL: localModelsURL,
                    bridgeStateURL: bridgeStateURL,
                    iCloudContainerIdentifier: MappedFileProviderContract.iCloudContainerIdentifier,
                    iCloudContainerProvider: { _ in
                        availableBox.withLock { $0 } ? containerURL : nil
                    },
                    startDownloading: { url in
                        dlReqBox.withLock { $0.append(url) }
                        if let hook = dlHookBox.withLock({ $0 }) {
                            try hook(url)
                        }
                    },
                    darwinNotificationName: MappedFileProviderContract.darwinDidChangeNotification,
                    onDarwinNotify: {
                        notifyBox.withLock { $0 += 1 }
                    },
                    now: { clockBox.withLock { $0 } },
                    downloadTimeout: 2.0,
                    downloadPollInterval: 0.02,
                    localizationProvider: { langBox.withLock { $0 } },
                )
                return MappedFileProviderStore(config: config)
            }

            func cleanup() {
                store?.unregisterLocalStateRegistrations()
                try? FileManager.default.removeItem(at: tempRoot)
            }

            func writeActiveArea(kind: String, isDebug: Bool = false, iCloudFolderName: String = "FlowDown") throws {
                let record = ActiveAreaBridgeRecord(
                    version: 1,
                    kind: kind,
                    isDebug: isDebug,
                    iCloudFolderName: iCloudFolderName,
                    updatedAtMs: ConversationTimestamp.milliseconds(of: nowBox.withLock { $0 }),
                )
                let data = try JSONEncoder().encode(record)
                try data.write(to: bridgeStateURL.appendingPathComponent("active-area.json"), options: .atomic)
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
                modifiedMs: Int64 = 1_700_000_000_000,
            ) throws -> URL {
                let modelsDir = areaRoot.appendingPathComponent("Models", isDirectory: true)
                try FileManager.default.createDirectory(at: modelsDir, withIntermediateDirectories: true)
                let model = CloudModelFile(
                    objectId: objectId,
                    deviceId: "test-device",
                    model_identifier: "gpt-test",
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
                    comment: "",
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
        func `root listing shows existing shared files plus three protected virtual roots`() throws {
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
            #expect(zhHans[.localModels] == "本地模型")

            f.languageBox.withLock { $0 = "zh-Hant" }
            let zhHant = f.store.virtualRootDisplayNames()
            #expect(zhHant[.conversations] == "對話")
            #expect(zhHant[.cloudModels] == "雲端模型")
            #expect(zhHant[.localModels] == "本地模型")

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
            #expect(packages.count == 5)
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
        func `evicted icloud placeholder is listed without materializing and downloads on demand`() throws {
            let f = try Fixture()
            defer { f.cleanup() }
            try f.writeActiveArea(kind: "icloud", isDebug: false, iCloudFolderName: "FlowDown")

            let iCloudRoot = f.fakeICloudContainerURL.appendingPathComponent("FlowDown", isDirectory: true)
            let dayDir = iCloudRoot.appendingPathComponent("Conversations/2026-12/2026-12-22", isDirectory: true)
            try FileManager.default.createDirectory(at: dayDir, withIntermediateDirectories: true)

            let pkgName = "08-04-27-a1b2c3d4.fdconv"
            let relPath = "2026-12/2026-12-22/\(pkgName)"
            let placeholderURL = dayDir.appendingPathComponent(".\(pkgName).icloud", isDirectory: false)
            try Data("placeholder".utf8).write(to: placeholderURL)

            let convId = "a1b2c3d4-0000-4000-8000-000000000001"
            let creationMs: Int64 = 1_797_926_667_000
            try f.writeTitles([
                relPath: TitleBridgeEntry(id: convId, title: "Cloud Evicted Chat", creationMs: creationMs, modifiedMs: creationMs),
            ])

            // Enumerate — must NOT trigger any download!
            let entries = try f.store.children(of: NSFileProviderItemIdentifier("convdir:2026-12/2026-12-22"))
            #expect(f.downloadRequests.withLock { $0.isEmpty })
            #expect(entries.count == 1)
            let evicted = try #require(entries.first)
            #expect(evicted.identifier == "convpkg:\(relPath)")
            #expect(evicted.name == "Cloud Evicted Chat.fdconv")
            #expect(evicted.isDownloaded == false)

            let fpItem = FileProviderItem.make(entry: evicted, rootName: "FlowDown")
            let ubiquitous = try #require(fpItem as? UbiquitousFileProviderItem)
            #expect(ubiquitous.responds(to: #selector(getter: NSFileProviderItemProtocol.isDownloaded)))
            #expect(ubiquitous.isDownloaded == false)

            // Verify local-state registration points OUTSIDE the iCloud container!
            let iCloudConvRoot = iCloudRoot.appendingPathComponent("Conversations", isDirectory: true)
            let localState = FDConvStore.localStateFolder(forRoot: iCloudConvRoot)
            #expect(!localState.path.hasPrefix(f.fakeICloudContainerURL.path))
            #expect(localState.standardizedFileURL == f.bridgeStateURL.appendingPathComponent("local-state", isDirectory: true).standardizedFileURL)

            // Simulate on-demand download when startProvidingItem is invoked.
            let realPkgURL = dayDir.appendingPathComponent(pkgName, isDirectory: true)
            f.downloadHook.withLock { hook in
                hook = { requestedURL in
                    if requestedURL.standardizedFileURL == realPkgURL.standardizedFileURL {
                        try? FileManager.default.removeItem(at: placeholderURL)
                        let header = PISessionHeader(id: convId, timestamp: ConversationTimestamp.string(milliseconds: creationMs))
                        let jsonl = try ConversationFileWriter.newFile(header: header)
                        try ConversationPackage.write(jsonl: jsonl, attachments: [:], to: realPkgURL)
                    }
                }
            }

            let mirrorURL = try #require(f.store.urlForItem(withPersistentIdentifier: evicted.itemIdentifier))
            #expect(mirrorURL.path.hasPrefix(f.mirrorRootURL.path))
            try f.store.startProvidingItem(at: mirrorURL)
            #expect(!f.downloadRequests.withLock { $0.isEmpty })
            #expect(FileManager.default.fileExists(atPath: ConversationPackage.jsonlURL(package: mirrorURL).path))

            // Also verify nil ubiquity container falls back cleanly without crashing!
            f.iCloudAvailable.withLock { $0 = false }
            f.store.invalidateAreaCache()
            let fallbackList = try f.store.children(of: MappedRootKind.conversations.itemIdentifier)
            #expect(fallbackList.isEmpty)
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

            let expectedNewId = MappedFileProviderStore.deterministicRestoredConversationId(oldId: oldId, deletedAtMs: deletedAtMs)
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

        // MARK: - 8. Cloud Models Secret Guard, Listing, Rename, Edit, Delete & Import Rejection

        @Test
        func `cloud models hides secret-bearing files and supports clean rename edit delete and import`() throws {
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

            // Secret-bearing models that MUST be hidden!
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
            #expect(MappedModelSecretGuard.hasPlaintextSecrets(in: Data(#"{"objectId":"j1","token":"sk-1"}"#.utf8)))
            #expect(MappedModelSecretGuard.hasPlaintextSecrets(in: Data(#"{"objectId":"j2","headers":{"X-Key":"abc"}}"#.utf8)))
            #expect(MappedModelSecretGuard.hasPlaintextSecrets(in: Data(#"{"objectId":"j3","endpoint":"https://u:p@host/v1"}"#.utf8)))
            #expect(MappedModelSecretGuard.hasPlaintextSecrets(in: Data(#"{"objectId":"j4","endpoint":"https://host/v1?key=livekey"}"#.utf8)))
            #expect(MappedModelSecretGuard.hasPlaintextSecrets(in: Data(#"{"objectId":"j5","bodyFields":"{\"password\":\"p@ss\"}"}"#.utf8)))
            #expect(MappedModelSecretGuard.hasPlaintextSecrets(in: Data("not-json".utf8)))
            #expect(!MappedModelSecretGuard.hasPlaintextSecrets(in: Data(#"{"objectId":"j6","token":"","headers":{},"endpoint":"https://host/v1","bodyFields":"{\"max_tokens\":1024}"}"#.utf8)))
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
            #expect(!MappedModelSecretGuard.hasPlaintextSecrets(in: sanitizedBytes))
            #expect(!String(decoding: sanitizedBytes, as: UTF8.self).contains("canary-"))

            // Listing exposes ONLY the clean model!
            let listed = try f.store.children(of: MappedRootKind.cloudModels.itemIdentifier)
            #expect(listed.count == 1)
            let modelEntry = try #require(listed.first)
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
        func `file provider entitlements declare app group and iCloud container`() throws {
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

            let iCloudContainers = try #require(plist["com.apple.developer.icloud-container-identifiers"] as? [String])
            #expect(iCloudContainers.contains("iCloud.wiki.qaq.flow.sync"))

            let ubiquityContainers = try #require(plist["com.apple.developer.ubiquity-container-identifiers"] as? [String])
            #expect(ubiquityContainers.contains("iCloud.wiki.qaq.flow.sync"))

            let services = try #require(plist["com.apple.developer.icloud-services"] as? [String])
            #expect(services.contains("CloudDocuments"))
        }
    }

#endif
