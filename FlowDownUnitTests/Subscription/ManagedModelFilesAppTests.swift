#if !targetEnvironment(macCatalyst)

    import Combine
    import FileProvider
    @preconcurrency @testable import FlowDown
    import Foundation
    import os
    @testable import Storage
    import Testing
    import UniformTypeIdentifiers

    /// End-to-end tests for the Subscription Models (`订阅模型`) folder in the iOS Files app across both local mode and
    /// `FilesCopy` (iCloud sync) mode.
    @Suite(.serialized, .globalAppState)
    struct ManagedModelFilesAppTests {
        private static let extensionBundle: Bundle = Bundle.main.builtInPlugInsURL
            .flatMap { Bundle(url: $0.appendingPathComponent("FlowDownFileProvider.appex", isDirectory: true)) } ?? .main

        enum StorageMode: String, CaseIterable, Sendable {
            case local
            case filesCopy
        }

        // MARK: - Lightweight Store Harness

        private final class StoreFixture: @unchecked Sendable {
            let tempRoot: URL
            let groupRoot: URL
            let sharedFolderURL: URL
            let mirrorRootURL: URL
            let localDataURL: URL
            let localModelsURL: URL
            let bridgeStateURL: URL
            let copyURL: URL
            let requests: FilesRequestStore
            let areaURL: URL
            let mode: StorageMode

            let languageBox = OSAllocatedUnfairLock<String?>(initialState: "en")
            let nowBox = OSAllocatedUnfairLock<Date>(initialState: Date(timeIntervalSince1970: 1_766_500_000))
            let darwinNotifyCount = OSAllocatedUnfairLock(initialState: 0)
            let store: MappedFileProviderStore

            init(mode: StorageMode) throws {
                self.mode = mode
                let fm = FileManager.default
                tempRoot = fm.temporaryDirectory.appendingPathComponent("fdmm-files-app-\(UUID().uuidString)", isDirectory: true)
                groupRoot = tempRoot.appendingPathComponent("AppGroup", isDirectory: true)
                sharedFolderURL = SharedFiles.folderURL(containerURL: groupRoot)
                mirrorRootURL = SharedFiles.mirrorURL(folderURL: sharedFolderURL)
                let flowDownDir = groupRoot.appendingPathComponent("FlowDown", isDirectory: true)
                localDataURL = flowDownDir.appendingPathComponent("LocalData", isDirectory: true)
                localModelsURL = flowDownDir.appendingPathComponent("Models.Local", isDirectory: true)
                bridgeStateURL = flowDownDir.appendingPathComponent("FileProviderState", isDirectory: true)
                copyURL = FilesCopy.rootURL(containerURL: groupRoot)
                requests = FilesRequestStore(containerURL: groupRoot)
                areaURL = mode == .filesCopy ? copyURL : localDataURL

                _ = try SharedFiles.prepareFolder(at: sharedFolderURL)
                for folder in [
                    bridgeStateURL,
                    localModelsURL,
                    areaURL.appendingPathComponent(DataAreaLayout.conversations, isDirectory: true),
                    areaURL.appendingPathComponent(DataAreaLayout.models, isDirectory: true),
                    areaURL.appendingPathComponent(DataAreaLayout.managedModels, isDirectory: true),
                    areaURL.appendingPathComponent(DataAreaLayout.deleted, isDirectory: true),
                ] {
                    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                }

                let notifyBox = darwinNotifyCount
                let langBox = languageBox
                let clockBox = nowBox
                var config = MappedFileProviderConfig(
                    sharedFolderURL: sharedFolderURL,
                    mirrorRootURL: mirrorRootURL,
                    localDataURL: localDataURL,
                    localModelsURL: localModelsURL,
                    bridgeStateURL: bridgeStateURL,
                    copyURL: copyURL,
                    requests: requests,
                    darwinNotificationName: MappedFileProviderContract.darwinDidChangeNotification,
                    onDarwinNotify: { notifyBox.withLock { $0 += 1 } },
                    now: { clockBox.withLock { $0 } },
                    localizationProvider: { langBox.withLock { $0 } },
                )
                config.textBundle = ManagedModelFilesAppTests.extensionBundle
                store = MappedFileProviderStore(config: config)

                if mode == .filesCopy {
                    try FilesCopyState(areaId: "area-1", isComplete: true).write(root: copyURL)
                }
                try writeActiveArea(language: "en")
            }

            func cleanup() {
                store.unregisterLocalStateRegistrations()
                try? FileManager.default.removeItem(at: tempRoot)
            }

            func writeActiveArea(language: String?) throws {
                let record = ActiveAreaBridgeRecord(
                    kind: mode == .filesCopy ? "icloud" : "local",
                    isDebug: false,
                    iCloudFolderName: "FlowDown",
                    updatedAtMs: ConversationTimestamp.milliseconds(of: nowBox.withLock { $0 }),
                    language: language,
                    areaId: mode == .filesCopy ? "area-1" : nil,
                )
                try JSONEncoder().encode(record).write(
                    to: bridgeStateURL.appendingPathComponent("active-area.json"),
                    options: .atomic,
                )
                store.invalidateAreaCache()
            }

            @discardableResult
            func writeSubscriptionModel(_ file: ManagedModelFile) throws -> URL {
                let url = areaURL
                    .appendingPathComponent(DataAreaLayout.managedModels, isDirectory: true)
                    .appendingPathComponent("\(file.objectId).fdmm", isDirectory: false)
                try file.encode().write(to: url, options: .atomic)
                return url
            }

            @discardableResult
            func writeCloudModel(objectId: String, name: String) throws -> URL {
                let model = CloudModelFile(
                    objectId: objectId,
                    deviceId: "device",
                    model_identifier: "a/model",
                    model_list_endpoint: "",
                    creation: Date(timeIntervalSince1970: 1_766_000_000),
                    modified: Date(timeIntervalSince1970: 1_766_000_000),
                    endpoint: "https://model.example.invalid/v1/chat/completions",
                    name: name,
                )
                let url = areaURL
                    .appendingPathComponent(DataAreaLayout.models, isDirectory: true)
                    .appendingPathComponent("\(objectId).fdmodel", isDirectory: false)
                try model.encode().write(to: url, options: .atomic)
                return url
            }
        }

        private static func makeAccount(
            id: String = UUID().uuidString,
            provider: String = "chatgpt",
            email: String = "user@example.com",
            region: String? = nil,
            keyHash: String? = nil,
            models: [ManagedModelFile.Model]? = nil,
        ) -> ManagedModelFile {
            let defaultModels = [
                ManagedModelFile.Model(
                    identifier: "gpt-test",
                    name: "GPT Test",
                    capabilities: [.tool, .visual],
                    contextLength: 272_000,
                    isEnabled: true,
                    wireFormat: "responses",
                    mandatoryReasoning: false,
                ),
            ]
            return ManagedModelFile(
                objectId: id,
                provider: provider,
                account: ManagedModelFile.Account(
                    subject: "sub-\(id)",
                    email: email,
                    clientID: "client-id",
                    region: region,
                    keyHash: keyHash,
                ),
                models: models ?? defaultModels,
                creation: Date(timeIntervalSince1970: 1_766_000_000),
            )
        }

        // MARK: - 1. Root Enumeration & 8-Language Localization (Local & FilesCopy)

        @Test(arguments: StorageMode.allCases)
        func `root listing includes Subscription Models alongside Cloud Models Conversations and Local Models`(mode: StorageMode) throws {
            let f = try StoreFixture(mode: mode)
            defer { f.cleanup() }

            let account = Self.makeAccount(id: "aaaaaaaa-1111-4111-8111-111111111111", provider: "chatgpt", email: "user@example.com")
            try f.writeSubscriptionModel(account)

            let enRoots = try f.store.children(of: .rootContainer)
            let enNames = Set(enRoots.map(\.name))
            #expect(enNames.isSuperset(of: ["Conversations", "Cloud Models", "Subscription Models", "Local Models"]))

            let subRoot = try #require(enRoots.first { $0.identifier == MappedRootKind.subscriptionModels.rawValue })
            #expect(subRoot.name == "Subscription Models")
            #expect(subRoot.childCount == 1)
            #expect(subRoot.capabilities == [.allowsContentEnumerating, .allowsAddingSubItems])

            // Verify all 8 localized folder names (including zh-Hans 订阅模型).
            let expectedLocalizations: [(String, String)] = [
                ("en", "Subscription Models"),
                ("zh-Hans", "订阅模型"),
                ("zh-Hant", "訂閱模型"),
                ("ja", "サブスクリプションモデル"),
                ("ko", "구독 모델"),
                ("de", "Abo-Modelle"),
                ("fr", "Modèles d’abonnement"),
                ("es", "Modelos de suscripción"),
            ]
            for (lang, expectedName) in expectedLocalizations {
                try f.writeActiveArea(language: lang)
                let names = f.store.virtualRootDisplayNames()
                #expect(names[.subscriptionModels] == expectedName, "mismatch for \(lang)")
                #expect(!expectedName.contains("\u{00B7}") && !expectedName.contains("•"))
            }

            // Virtual root is protected against rename, delete, trash, reparent, and directory creation.
            let rootID = MappedRootKind.subscriptionModels.itemIdentifier
            #expect(throws: MappedFileProviderError.protectedItem(MappedRootKind.subscriptionModels.rawValue)) {
                _ = try f.store.renameItem(withIdentifier: rootID, toName: "Renamed")
            }
            #expect(throws: MappedFileProviderError.protectedItem(MappedRootKind.subscriptionModels.rawValue)) {
                _ = try f.store.deleteItem(withIdentifier: rootID)
            }
            #expect(throws: MappedFileProviderError.protectedItem(MappedRootKind.subscriptionModels.rawValue)) {
                _ = try f.store.trashItem(withIdentifier: rootID)
            }
            #expect(throws: MappedFileProviderError.protectedItem(MappedRootKind.subscriptionModels.rawValue)) {
                _ = try f.store.reparentItem(withIdentifier: rootID, toParentItemWithIdentifier: .rootContainer, newName: nil)
            }
            #expect(throws: MappedFileProviderError.self) {
                _ = try f.store.createDirectory(withName: "Subdir", inParentItemIdentifier: rootID)
            }
        }

        // MARK: - 2. Human-Readable Naming, Sanitization, Deduplication & UTType

        @Test(arguments: StorageMode.allCases)
        func `subscription model filenames format provider and account names sanitize illegal characters and deduplicate collisions`(mode: StorageMode) throws {
            let f = try StoreFixture(mode: mode)
            defer { f.cleanup() }

            let chat1 = Self.makeAccount(id: "11111111-1111-4111-8111-111111111111", provider: "chatgpt", email: "user@example.com")
            let chat2 = Self.makeAccount(id: "22222222-2222-4222-8222-222222222222", provider: "chatgpt", email: "user@example.com")
            let router = Self.makeAccount(id: "33333333-3333-4333-8333-333333333333", provider: "openrouter", email: "Work Key", keyHash: "abc123def456")
            let kimi = Self.makeAccount(id: "44444444-4444-4444-8444-444444444444", provider: "kimi-code", email: "", region: "china")
            let openCode = Self.makeAccount(id: "55555555-5555-4555-8555-555555555555", provider: "opencode-go", email: "team/ops:prod")
            let future = Self.makeAccount(id: "66666666-6666-4666-8666-666666666666", provider: "future-ai", email: "alice@example.com")

            for account in [chat1, chat2, router, kimi, openCode, future] {
                try f.writeSubscriptionModel(account)
            }

            let entries = try f.store.children(of: MappedRootKind.subscriptionModels.itemIdentifier)
            let byID = Dictionary(uniqueKeysWithValues: entries.map { ($0.identifier, $0) })

            #expect(byID["smodel:\(chat1.objectId).fdmm"]?.name == "ChatGPT (user@example.com) (11111111).fdmm")
            #expect(byID["smodel:\(chat2.objectId).fdmm"]?.name == "ChatGPT (user@example.com) (22222222).fdmm")
            #expect(byID["smodel:\(router.objectId).fdmm"]?.name == "OpenRouter (Work Key).fdmm")
            #expect(byID["smodel:\(kimi.objectId).fdmm"]?.name == "Kimi Code.fdmm")
            #expect(byID["smodel:\(openCode.objectId).fdmm"]?.name == "OpenCode Go (team-ops-prod).fdmm")
            #expect(byID["smodel:\(future.objectId).fdmm"]?.name == "future-ai (alice@example.com).fdmm")

            // Known-provider items allow read/write/delete, never rename/reparent; unknown providers are read/delete only.
            let routerEntry = try #require(byID["smodel:\(router.objectId).fdmm"])
            #expect(routerEntry.typeIdentifier == "wiki.qaq.fdmm")
            #expect(routerEntry.capabilities == [.allowsReading, .allowsWriting, .allowsDeleting])
            #expect(!routerEntry.capabilities.contains(.allowsRenaming))
            #expect(!routerEntry.capabilities.contains(.allowsReparenting))

            let futureEntry = try #require(byID["smodel:\(future.objectId).fdmm"])
            #expect(futureEntry.capabilities == [.allowsReading, .allowsDeleting])

            let fpItem = FileProviderItem.make(entry: routerEntry, rootName: "FlowDown")
            #expect(fpItem.contentType == (UTType("wiki.qaq.fdmm") ?? .data))
            if mode == .local {
                #expect(routerEntry.isDownloaded == nil)
                #expect(!(fpItem is UbiquitousFileProviderItem))
            } else {
                #expect(routerEntry.isDownloaded == true)
                #expect(fpItem is UbiquitousFileProviderItem)
            }

            // Single ChatGPT account gets plain "ChatGPT (user@example.com).fdmm" without suffix.
            _ = try f.store.deleteItem(withIdentifier: NSFileProviderItemIdentifier("smodel:\(chat2.objectId).fdmm"))
            let afterDelete = try f.store.children(of: MappedRootKind.subscriptionModels.itemIdentifier)
            #expect(afterDelete.first { $0.identifier == "smodel:\(chat1.objectId).fdmm" }?.name == "ChatGPT (user@example.com).fdmm")
        }

        // MARK: - 3. Rename Disallowed

        @Test(arguments: StorageMode.allCases)
        func `renaming or reparenting a subscription model is disallowed`(mode: StorageMode) throws {
            let f = try StoreFixture(mode: mode)
            defer { f.cleanup() }

            let account = Self.makeAccount(id: "77777777-7777-4777-8777-777777777777", provider: "chatgpt", email: "user@example.com")
            try f.writeSubscriptionModel(account)
            let itemID = NSFileProviderItemIdentifier("smodel:\(account.objectId).fdmm")

            let entry = try f.store.entry(for: itemID)
            #expect(!entry.capabilities.contains(.allowsRenaming))
            #expect(!entry.capabilities.contains(.allowsReparenting))

            let renameError = #expect(throws: MappedFileProviderError.self) {
                _ = try f.store.renameItem(withIdentifier: itemID, toName: "My Custom Name.fdmm")
            }
            if case .unsupportedOperation? = renameError {
                // expected
            } else {
                Issue.record("expected unsupportedOperation on rename, got \(String(describing: renameError))")
            }

            let reparentError = #expect(throws: MappedFileProviderError.self) {
                _ = try f.store.reparentItem(
                    withIdentifier: itemID,
                    toParentItemWithIdentifier: MappedRootKind.cloudModels.itemIdentifier,
                    newName: "Moved.fdmm",
                )
            }
            if case .unsupportedOperation? = reparentError {
                // expected
            } else {
                Issue.record("expected unsupportedOperation on reparent, got \(String(describing: reparentError))")
            }

            #expect(try f.store.entry(for: itemID).name == "ChatGPT (user@example.com).fdmm")
        }

        // MARK: - 4. Strict Isolation from Cloud Models

        @Test(arguments: StorageMode.allCases)
        func `subscription models and cloud models stay strictly isolated`(mode: StorageMode) throws {
            let f = try StoreFixture(mode: mode)
            defer { f.cleanup() }

            let sub = Self.makeAccount(id: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa", provider: "chatgpt", email: "sub@example.com")
            try f.writeSubscriptionModel(sub)
            // Erroneously placed .fdmm inside Models/ must never show up anywhere.
            try sub.encode().write(to: f.areaURL.appendingPathComponent("Models/\(sub.objectId).fdmm"))

            let cloudURL = try f.writeCloudModel(objectId: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb", name: "My Cloud Model")
            // Erroneously placed .fdmodel inside ManagedModels/ must never show up anywhere.
            try Data(contentsOf: cloudURL).write(to: f.areaURL.appendingPathComponent("ManagedModels/bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb.fdmodel"))

            let cloudEntries = try f.store.children(of: MappedRootKind.cloudModels.itemIdentifier)
            let subEntries = try f.store.children(of: MappedRootKind.subscriptionModels.itemIdentifier)

            #expect(cloudEntries.map(\.identifier) == ["cmodel:bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb.fdmodel"])
            #expect(subEntries.map(\.identifier) == ["smodel:aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa.fdmm"])
            #expect(!cloudEntries.contains { $0.identifier.contains("fdmm") || $0.name.contains("fdmm") })
            #expect(!subEntries.contains { $0.identifier.contains("fdmodel") || $0.name.contains("fdmodel") })

            #expect(MappedItemID.parse(raw: "cmodel:\(sub.objectId).fdmm") == nil)
            #expect(MappedItemID.parse(raw: "smodel:bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb.fdmodel") == nil)

            // Cross-folder drag-in imports must fail both ways.
            let externalDir = f.tempRoot.appendingPathComponent("External", isDirectory: true)
            try FileManager.default.createDirectory(at: externalDir, withIntermediateDirectories: true)
            let externalSub = externalDir.appendingPathComponent("dragged.fdmm")
            try sub.encode().write(to: externalSub)
            let externalSubRenamed = externalDir.appendingPathComponent("disguised.fdmodel")
            try sub.encode().write(to: externalSubRenamed)
            let externalCloud = externalDir.appendingPathComponent("dragged.fdmodel")
            try Data(contentsOf: cloudURL).write(to: externalCloud)
            let externalCloudRenamed = externalDir.appendingPathComponent("disguised.fdmm")
            try Data(contentsOf: cloudURL).write(to: externalCloudRenamed)

            #expect(throws: MappedFileProviderError.self) {
                _ = try f.store.importDocument(at: externalSub, toParentItemIdentifier: MappedRootKind.cloudModels.itemIdentifier)
            }
            #expect(throws: MappedFileProviderError.self) {
                _ = try f.store.importDocument(at: externalSubRenamed, toParentItemIdentifier: MappedRootKind.cloudModels.itemIdentifier)
            }
            #expect(throws: MappedFileProviderError.self) {
                _ = try f.store.importDocument(at: externalCloud, toParentItemIdentifier: MappedRootKind.subscriptionModels.itemIdentifier)
            }
            #expect(throws: MappedFileProviderError.self) {
                _ = try f.store.importDocument(at: externalCloudRenamed, toParentItemIdentifier: MappedRootKind.subscriptionModels.itemIdentifier)
            }
        }

        // MARK: - 5. Zero Credentials & Fail-Closed Validation on Read, Modify, and Import

        @Test(arguments: StorageMode.allCases)
        func `served files contain zero credentials and fail-closed validation rejects credential-bearing corrupt and unknown-provider files`(mode: StorageMode) throws {
            let f = try StoreFixture(mode: mode)
            defer { f.cleanup() }

            let account = Self.makeAccount(
                id: "cccccccc-1111-4111-8111-111111111111",
                provider: "openrouter",
                email: "FlowDown",
                keyHash: "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
            )
            try f.writeSubscriptionModel(account)

            // Materializing a valid file serves zero credential keys.
            let itemID = NSFileProviderItemIdentifier("smodel:\(account.objectId).fdmm")
            let mirrorURL = try #require(f.store.urlForItem(withPersistentIdentifier: itemID))
            try f.store.startProvidingItem(at: mirrorURL)
            let servedData = try Data(contentsOf: mirrorURL)
            #expect(!FilesManagedModelFile.hasCredentialKeys(in: servedData))
            #expect(try ManagedModelFile.decode(from: servedData) == account)

            // Credential-tainted file on disk must be refused on open and never copied to mirror.
            let taintedID = "dddddddd-1111-4111-8111-111111111111"
            var taintedPlist = try #require(
                PropertyListSerialization.propertyList(from: Self.makeAccount(id: taintedID).encode(), format: nil) as? [String: Any],
            )
            taintedPlist["access_token"] = "canary-subscription-secret"
            let taintedData = try PropertyListSerialization.data(fromPropertyList: taintedPlist, format: .xml, options: 0)
            let taintedURL = f.areaURL.appendingPathComponent("ManagedModels/\(taintedID).fdmm")
            try taintedData.write(to: taintedURL)

            let taintedItemID = NSFileProviderItemIdentifier("smodel:\(taintedID).fdmm")
            let taintedEntry = try f.store.entry(for: taintedItemID)
            #expect(!taintedEntry.capabilities.contains(.allowsWriting))
            let taintedMirror = try #require(f.store.urlForItem(withPersistentIdentifier: taintedItemID))
            #expect(throws: MappedFileProviderError.unavailable(.modelKeepsKey)) {
                try f.store.startProvidingItem(at: taintedMirror)
            }
            #expect(!FileManager.default.fileExists(atPath: taintedMirror.path))

            // Attempting to write credentials back via saveChange must reject and leave zero canary bytes in mirror or Unsaved.
            var editedPlist = try #require(PropertyListSerialization.propertyList(from: servedData, format: nil) as? [String: Any])
            var accountDict = try #require(editedPlist["account"] as? [String: Any])
            accountDict["ext_agent_host_id"] = "canary-host-secret"
            editedPlist["account"] = accountDict
            let editedWithSecret = try PropertyListSerialization.data(fromPropertyList: editedPlist, format: .xml, options: 0)
            try editedWithSecret.write(to: mirrorURL, options: .atomic)

            _ = f.store.saveChange(at: mirrorURL)
            #expect(!FileManager.default.fileExists(atPath: mirrorURL.path), "credential-tainted mirror file must be removed")
            let unsavedDir = f.bridgeStateURL.appendingPathComponent(FileProviderBridgeContract.unsavedFolderName, isDirectory: true)
            for case let url as URL in FileManager.default.enumerator(at: unsavedDir, includingPropertiesForKeys: nil) ?? FileManager.DirectoryEnumerator()
                where !url.hasDirectoryPath
            {
                #expect(try Data(contentsOf: url).range(of: Data("canary-host-secret".utf8)) == nil)
            }
            let markedEntry = try f.store.entry(for: itemID)
            #expect(markedEntry.unsavedReason != nil)

            // Import rejection cases: corrupt, non-.fdmm, unknown provider, newer formatVersion, credential keys.
            let externalDir = f.tempRoot.appendingPathComponent("Imports", isDirectory: true)
            try FileManager.default.createDirectory(at: externalDir, withIntermediateDirectories: true)

            let corruptURL = externalDir.appendingPathComponent("corrupt.fdmm")
            try Data("not a plist <<<".utf8).write(to: corruptURL)
            #expect(throws: MappedFileProviderError.self) {
                _ = try f.store.importDocument(at: corruptURL, toParentItemIdentifier: MappedRootKind.subscriptionModels.itemIdentifier)
            }

            let wrongExtURL = externalDir.appendingPathComponent("valid.plist")
            try Self.makeAccount(id: "eeeeeeee-1111-4111-8111-111111111111").encode().write(to: wrongExtURL)
            #expect(throws: MappedFileProviderError.self) {
                _ = try f.store.importDocument(at: wrongExtURL, toParentItemIdentifier: MappedRootKind.subscriptionModels.itemIdentifier)
            }

            let unknownProviderURL = externalDir.appendingPathComponent("unknown.fdmm")
            try Self.makeAccount(id: "eeeeeeee-2222-4222-8222-222222222222", provider: "unknown-vendor").encode().write(to: unknownProviderURL)
            #expect(throws: MappedFileProviderError.self) {
                _ = try f.store.importDocument(at: unknownProviderURL, toParentItemIdentifier: MappedRootKind.subscriptionModels.itemIdentifier)
            }

            let newerVersionURL = externalDir.appendingPathComponent("newer.fdmm")
            try SubscriptionAccounts.ofNewerVersion(Self.makeAccount(id: "eeeeeeee-3333-4333-8333-333333333333")).write(to: newerVersionURL)
            #expect(throws: MappedFileProviderError.self) {
                _ = try f.store.importDocument(at: newerVersionURL, toParentItemIdentifier: MappedRootKind.subscriptionModels.itemIdentifier)
            }

            for forbiddenKey in ["access_token", "refresh_token", "id_token", "token", "api_key", "authorization", "secret", "password", "ext_agent_host_id"] {
                var badPlist = try #require(
                    PropertyListSerialization.propertyList(from: Self.makeAccount(id: "eeeeeeee-4444-4444-8444-444444444444").encode(), format: nil) as? [String: Any],
                )
                badPlist[forbiddenKey] = "canary-value"
                let badURL = externalDir.appendingPathComponent("bad-\(forbiddenKey).fdmm")
                try PropertyListSerialization.data(fromPropertyList: badPlist, format: .xml, options: 0).write(to: badURL)
                #expect(throws: MappedFileProviderError.plaintextSecretsRejected, "key \(forbiddenKey) must be rejected") {
                    _ = try f.store.importDocument(at: badURL, toParentItemIdentifier: MappedRootKind.subscriptionModels.itemIdentifier)
                }
            }

            // Valid import succeeds (including tombstone collision -> fresh objectId in local mode; FilesCopy queues import request).
            let tombstonedID = "ffffffff-1111-4111-8111-111111111111"
            if mode == .local {
                try Data().write(to: f.areaURL.appendingPathComponent("Deleted/\(tombstonedID).fdmm"))
            }
            let validImport = Self.makeAccount(id: tombstonedID, provider: "opencode-go", email: "Imported Team")
            let validImportURL = externalDir.appendingPathComponent("valid-import.fdmm")
            try validImport.encode().write(to: validImportURL)
            let imported = try f.store.importDocument(at: validImportURL, toParentItemIdentifier: MappedRootKind.subscriptionModels.itemIdentifier)
            #expect(imported.entry.name == "OpenCode Go (Imported Team).fdmm")
            if mode == .local {
                #expect(imported.entry.identifier != "smodel:\(tombstonedID).fdmm", "tombstone collision must assign a fresh objectId")

                // Overwriting an existing non-tombstoned .fdmm in local mode advances modifiedMs past the existing file.
                let overwriteID = "aaaaaaaa-9999-4999-8999-999999999999"
                var existing = Self.makeAccount(id: overwriteID, provider: "chatgpt", email: "old@example.com")
                existing.modifiedMs = 1_766_900_000_000
                existing.modified = Date(timeIntervalSince1970: 1_766_900_000)
                try f.writeSubscriptionModel(existing)

                var olderImport = Self.makeAccount(id: overwriteID, provider: "chatgpt", email: "new@example.com")
                olderImport.modifiedMs = 1_766_000_000_000
                olderImport.modified = Date(timeIntervalSince1970: 1_766_000_000)
                let overwriteURL = externalDir.appendingPathComponent("overwrite.fdmm")
                try olderImport.encode().write(to: overwriteURL)
                _ = try f.store.importDocument(at: overwriteURL, toParentItemIdentifier: MappedRootKind.subscriptionModels.itemIdentifier)
                let overwritten = try ManagedModelFile.decode(from: Data(contentsOf: f.areaURL.appendingPathComponent("ManagedModels/\(overwriteID).fdmm")))
                #expect(overwritten.account.email == "new@example.com")
                #expect(overwritten.effectiveModifiedMs > existing.effectiveModifiedMs)
            } else {
                #expect(imported.entry.identifier == "smodel:\(tombstonedID).fdmm")
                #expect(f.requests.all().last?.action == .importSubscriptionModel)
            }
        }

        // MARK: - 6. Full App Integration: FilesCopy + FilesRequestRunner + Keychain & Default Model Cleanup

        @Test(.timeLimit(.minutes(1)), arguments: [false, true]) @MainActor
        func `deleting and modifying subscription models in Files syncs with FilesCopy cleans Keychain credentials and resets orphaned default model`(
            isSynced: Bool,
        ) async throws {
            try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
            let sandbox = try DataAreaSandbox("fdmm-files-integration-\(isSynced ? "icloud" : "local")")
            let group = sandbox.folder.appendingPathComponent("AppGroup", isDirectory: true)
            let sharedFolder = SharedFiles.folderURL(containerURL: group)
            _ = try SharedFiles.prepareFolder(at: sharedFolder)
            try FileManager.default.createDirectory(
                at: FileProviderBridgeContract.stateDirectoryURL(containerURL: group),
                withIntermediateDirectories: true,
            )

            let savedSource = FDConvSession.packageRootSource
            let savedSync = SyncSettings.isSyncEnabled
            let savedGuide = ConversationManager.shouldShowGuideMessage
            let savedAutoCreate = ConversationSelectionView.autoCreatesInitialConversationWhenEmpty
            let savedErase = SubscriptionAccountStore.eraseCredentials
            let savedDefault = ModelManager.ModelIdentifier.defaultModelForConversation
            let (defaults, defaultsSuite) = try StorageUnitTestSupport.makeDefaults("FDMMFilesIntegration")

            let credentials = SubscriptionCredentialMemoryStore()
            let server = ChatGPTTestServer()
            let browser = ChatGPTTestBrowser { page in try await ChatGPTTestBrowser.visit(server.allow(page)) }
            let sessions = SubscriptionSessions(
                store: credentials, client: server.client, kwwkHTTPClient: server.kwwkClient, kwwkRefreshHTTPClient: server.kwwkClient,
                signOutLimit: .seconds(2), revocationPauses: [.zero, .zero],
            )
            let signIn = SubscriptionSignIn(
                sessions: sessions, presenter: browser, timeLimit: .seconds(30), notifications: NotificationCenter(), kwwkLogin: server.login,
            )
            let accountSource = SubscriptionAccountSource(sessions: sessions, signIn: signIn, defaults: defaults)

            var activeArea: (any DataArea)?
            let cleanup: @MainActor () async -> Void = {
                FilesCopyKeeper.shared.closeForTesting()
                await FilesRequestRunner.shared.run()
                ConversationSessionManager.shared.closeAndInvalidateAllSessions()
                await ConversationManager.shared.files.resetAndStopReconciler()
                await SmallFilesCoordinator.shared.deactivate()
                await DataAreaQueue.drainAllQueues()
                FilesCopyKeeper.shared.closeForTesting()
                ConversationManager.resetFileProviderBridgeForTesting()
                FDConvDataArea.resetForTesting()
                SubscriptionAccountStore.eraseCredentials = savedErase
                ModelManager.ModelIdentifier.defaultModelForConversation = savedDefault
                defaults.removePersistentDomain(forName: defaultsSuite)
                FDConvSession.packageRootSource = savedSource
                SyncSettings.setSyncEnabled(savedSync)
                ConversationManager.shouldShowGuideMessage = savedGuide
                ConversationSelectionView.autoCreatesInitialConversationWhenEmpty = savedAutoCreate
                sandbox.finish()
            }

            do {
                try await SubscriptionTest.with(accounts: []) { manager in
                    ChatSelection.shared.select(.none)
                    ConversationSelectionView.autoCreatesInitialConversationWhenEmpty = false
                    ConversationManager.shouldShowGuideMessage = false
                    SyncSettings.setSyncEnabled(isSynced)
                    ModelManager.ModelIdentifier.defaultModelForConversation = ""
                    accountSource.connect(to: manager)

                    FDConvDataArea.resetForTesting()
                    FDConvDataArea.directoriesProvider = { sandbox.directories }
                    FDConvDataArea.versionProviderFactory = { FakeVersionProvider() }
                    FDConvDataArea.fileProviderContainerURLProvider = { group }
                    ConversationManager.fileProviderContainerURLProvider = { group }
                    FDConvDataArea.environmentProvider = { syncEnabled in
                        DataAreaEnvironment(
                            ubiquityContainer: syncEnabled ? sandbox.container : nil,
                            ubiquityIdentityToken: syncEnabled ? DataAreaSandbox.tokenA : nil,
                            syncEnabled: syncEnabled,
                            isDebug: false,
                        )
                    }
                    FDConvSession.packageRootSource = .init(resolve: { try FDConvDataArea.conversationsRoot() }, state: { FDConvDataArea.rootState() })
                    let opened = try await DataAreaQueue.shared.perform { try FDConvDataArea.reopen(post: false) }
                    sandbox.track(opened.area)
                    activeArea = opened.area
                    try #require(opened.area.kind == (isSynced ? .iCloud : .local))

                    await ConversationManager.switchDataArea(to: opened.area)
                    await SmallFilesCoordinator.shared.activate(area: opened.area)
                    await ConversationManager.shared.files.activeReconciler?.waitUntilIdle()

                    // Sign in to a real ChatGPT test account -> saves .fdmm + Keychain token + default model.
                    let signedIn = try await accountSource.signIn(to: .chatGPT)
                    let accountID = signedIn.accountID
                    await SubscriptionAccountStore.shared.waitForPendingWrites()

                    let expectedDefaultModel = ModelManager.ModelIdentifier.defaultModelForConversation
                    #expect(expectedDefaultModel.lowercased().hasPrefix("fdmm.\(accountID.lowercased())."))
                    #expect(((try? credentials.accountIDs()) ?? []).contains(accountID.lowercased()))

                    if isSynced {
                        FilesCopyKeeper.shared.changed(everything: true)
                        await FilesCopyKeeper.shared.drainForTesting()
                        #expect(FilesCopyState.read(root: FilesCopy.rootURL(containerURL: group))?.isComplete == true)
                        #expect(FileManager.default.fileExists(
                            atPath: FilesCopy.managedModelsURL(root: FilesCopy.rootURL(containerURL: group))
                                .appendingPathComponent("\(accountID).fdmm").path,
                        ))
                    }

                    // Build the File Provider extension store pointing at the same App Group container and local data area.
                    let makeFilesStore: () -> MappedFileProviderStore = {
                        var config = MappedFileProviderConfig(
                            sharedFolderURL: sharedFolder,
                            mirrorRootURL: SharedFiles.mirrorURL(folderURL: sharedFolder),
                            localDataURL: sandbox.directories.localData,
                            localModelsURL: FileProviderBridgeContract.sharedLocalModelsURL(containerURL: group),
                            bridgeStateURL: FileProviderBridgeContract.stateDirectoryURL(containerURL: group),
                            copyURL: FilesCopy.rootURL(containerURL: group),
                            requests: FilesRequestStore(containerURL: group),
                            darwinNotificationName: MappedFileProviderContract.darwinDidChangeNotification,
                            onDarwinNotify: {},
                            now: { Date() },
                            localizationProvider: { "en" },
                        )
                        config.textBundle = ManagedModelFilesAppTests.extensionBundle
                        return MappedFileProviderStore(config: config)
                    }

                    let filesStore = makeFilesStore()
                    defer { filesStore.unregisterLocalStateRegistrations() }

                    // 1. Files app sees the account (NEVER 0 items in iCloud FilesCopy mode!).
                    let listed = try filesStore.children(of: MappedRootKind.subscriptionModels.itemIdentifier)
                    #expect(listed.count == 1)
                    let entry = try #require(listed.first)
                    #expect(entry.identifier == "smodel:\(accountID).fdmm")
                    #expect(entry.name == "ChatGPT (a+b@example.com).fdmm")

                    // 2. Edit the .fdmm file via Files (toggle first model off) and confirm main app adopts it.
                    let mirrorURL = try #require(filesStore.urlForItem(withPersistentIdentifier: entry.itemIdentifier))
                    try filesStore.startProvidingItem(at: mirrorURL)
                    var edited = try ManagedModelFile.decode(from: Data(contentsOf: mirrorURL))
                    try #require(!edited.models.isEmpty)
                    edited.models[0].isEnabled = false
                    try edited.encode().write(to: mirrorURL, options: .atomic)
                    _ = try filesStore.itemChanged(at: mirrorURL)

                    if isSynced {
                        await FilesRequestRunner.shared.run()
                        await FilesCopyKeeper.shared.drainForTesting()
                        #expect(FilesRequestStore(containerURL: group).all().isEmpty)
                    } else {
                        await SmallFilesCoordinator.shared.reloadNow(kinds: [.managedModel])
                    }
                    #expect(SubscriptionAccountStore.shared.account(id: accountID)?.models.first?.isEnabled == false)

                    // 3. Delete the .fdmm file via Files -> tombstone written, file removed, Keychain cleared, default model reset!
                    _ = try filesStore.deleteItem(withIdentifier: entry.itemIdentifier)
                    if isSynced {
                        #expect(FilesRequestStore(containerURL: group).all().map(\.action) == [.deleteSubscriptionModel])
                        await FilesRequestRunner.shared.run()
                        await FilesCopyKeeper.shared.drainForTesting()
                        #expect(FilesRequestStore(containerURL: group).all().isEmpty)
                        #expect(!FileManager.default.fileExists(
                            atPath: FilesCopy.managedModelsURL(root: FilesCopy.rootURL(containerURL: group))
                                .appendingPathComponent("\(accountID).fdmm").path,
                        ))
                    } else {
                        SmallFilesCoordinator.shared.handleFileProviderExternalChange()
                        await SmallFilesCoordinator.shared.reloadNow(kinds: [.managedModel])
                    }

                    let area = try #require(activeArea)
                    #expect(SmallFileStore.hasDeletionMarker(id: accountID, kind: .managedModel, in: area))
                    #expect(!FileManager.default.fileExists(atPath: SmallFileKind.managedModel.fileURL(in: area, id: accountID).path))
                    #expect(SubscriptionAccountStore.shared.account(id: accountID) == nil)
                    #expect(SubscriptionAccountStore.shared.isRemoved(id: accountID))

                    // Wait for async sign-out task triggered by SubscriptionAccountStore.removals to clear Keychain.
                    try await ConvTest.waitUntil(timeout: .seconds(10)) {
                        ((try? credentials.accountIDs()) ?? []).isEmpty
                            && ModelManager.ModelIdentifier.defaultModelForConversation.isEmpty
                    }
                    #expect(((try? credentials.accountIDs()) ?? []).isEmpty)
                    #expect(ModelManager.ModelIdentifier.defaultModelForConversation.isEmpty)
                    #expect(try filesStore.children(of: MappedRootKind.subscriptionModels.itemIdentifier).isEmpty)

                    // 4. Re-importing a .fdmm with the tombstoned objectId assigns a fresh objectId (both local and iCloud).
                    let importFile = sandbox.folder.appendingPathComponent("reimport.fdmm")
                    try edited.encode().write(to: importFile)
                    _ = try filesStore.importDocument(at: importFile, toParentItemIdentifier: MappedRootKind.subscriptionModels.itemIdentifier)
                    if isSynced {
                        await FilesRequestRunner.shared.run()
                        await FilesCopyKeeper.shared.drainForTesting()
                        #expect(FilesRequestStore(containerURL: group).all().isEmpty)
                    } else {
                        await SmallFilesCoordinator.shared.reloadNow(kinds: [.managedModel])
                    }
                    let reimportedAccounts = SubscriptionAccountStore.shared.accounts.value
                    #expect(reimportedAccounts.count == 1)
                    let newAccount = try #require(reimportedAccounts.first)
                    #expect(newAccount.objectId.lowercased() != accountID.lowercased())
                    #expect(try filesStore.children(of: MappedRootKind.subscriptionModels.itemIdentifier).map(\.identifier) == ["smodel:\(newAccount.objectId).fdmm"])

                    withExtendedLifetime(accountSource) {}
                }
            } catch {
                await cleanup()
                throw error
            }
            await cleanup()
        }
    }

#endif
