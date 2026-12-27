import Foundation
@testable import Storage
import Testing

struct FilesManagedModelTests {
    private static func sampleFile(
        id: String = UUID().uuidString,
        provider: String = "chatgpt",
        email: String = "user@example.com",
        region: String? = nil,
        keyHash: String? = nil,
        modifiedMs: Int64 = 1_766_000_000_000,
    ) -> ManagedModelFile {
        var file = ManagedModelFile(
            objectId: id,
            provider: provider,
            account: .init(subject: "sub-1", email: email, clientID: "cid-1", region: region, keyHash: keyHash),
            models: [
                .init(
                    identifier: "gpt-test",
                    name: "GPT Test",
                    capabilities: [.tool, .visual],
                    contextLength: 128_000,
                    isEnabled: true,
                    wireFormat: "responses",
                    mandatoryReasoning: false,
                ),
            ],
            creation: Date(timeIntervalSince1970: 1_766_000_000),
        )
        file.modifiedMs = modifiedMs
        file.modified = Date(timeIntervalSince1970: TimeInterval(modifiedMs) / 1000.0)
        return file
    }

    @Test
    func `display titles format known and unknown providers cleanly`() {
        #expect(FilesManagedModelFile.displayTitle(for: Self.sampleFile(provider: "chatgpt", email: "a@b.com")) == "ChatGPT (a@b.com)")
        #expect(FilesManagedModelFile.displayTitle(for: Self.sampleFile(provider: "chatgpt", email: "")) == "ChatGPT")
        #expect(FilesManagedModelFile.displayTitle(for: Self.sampleFile(provider: "openrouter", email: "FlowDown")) == "OpenRouter (FlowDown)")
        #expect(FilesManagedModelFile.displayTitle(for: Self.sampleFile(provider: "openrouter", email: "OpenRouter")) == "OpenRouter")
        #expect(FilesManagedModelFile.displayTitle(for: Self.sampleFile(provider: "kimi-code", email: "", region: "china")) == "Kimi Code")
        #expect(FilesManagedModelFile.displayTitle(for: Self.sampleFile(provider: "opencode-go", email: "Workspace")) == "OpenCode Go (Workspace)")
        #expect(FilesManagedModelFile.displayTitle(for: Self.sampleFile(provider: "future-provider", email: "me@x.io")) == "future-provider (me@x.io)")
    }

    @Test
    func `credential guard allows all legitimate fields and rejects credential keys at any depth`() throws {
        let valid = Self.sampleFile(provider: "openrouter", email: "FlowDown", region: "global", keyHash: "0123456789abcdef")
        let validData = try valid.encode()
        #expect(!FilesManagedModelFile.hasCredentialKeys(in: validData))
        #expect(try FilesManagedModelFile.edited(validData) == valid)

        for key in ["access_token", "refresh_token", "id_token", "token", "tokens", "api_key", "authorization", "secret", "password", "ext_agent_host_id", "headers"] {
            var top = try #require(PropertyListSerialization.propertyList(from: validData, format: nil) as? [String: Any])
            top[key] = "secret-value"
            let topData = try PropertyListSerialization.data(fromPropertyList: top, format: .xml, options: 0)
            #expect(FilesManagedModelFile.hasCredentialKeys(in: topData), "top-level \(key)")
            #expect(throws: FilesChangeError.plaintextSecrets) { _ = try FilesManagedModelFile.edited(topData) }

            var nested = try #require(PropertyListSerialization.propertyList(from: validData, format: nil) as? [String: Any])
            var account = try #require(nested["account"] as? [String: Any])
            account[key] = "secret-value"
            nested["account"] = account
            let nestedData = try PropertyListSerialization.data(fromPropertyList: nested, format: .xml, options: 0)
            #expect(FilesManagedModelFile.hasCredentialKeys(in: nestedData), "nested \(key)")
            #expect(throws: FilesChangeError.plaintextSecrets) { _ = try FilesManagedModelFile.edited(nestedData) }
        }

        // Unknown provider is readable (usable) for future-proofing, but rejected on edit/import.
        let future = Self.sampleFile(provider: "future-vendor")
        let futureData = try future.encode()
        if case let .usable(decoded, _) = FilesManagedModelFile(data: futureData) {
            #expect(decoded == future)
        } else {
            Issue.record("expected future provider file without credentials to be usable for reading")
        }
        #expect(throws: FilesChangeError.self) { _ = try FilesManagedModelFile.edited(futureData) }
    }

    @Test
    func `bare key is rejected as a credential key while keyHash remains allowed`() throws {
        #expect(FilesManagedModelFile.isCredentialKey("key"))
        #expect(FilesManagedModelFile.isCredentialKey("Key"))
        #expect(FilesManagedModelFile.isCredentialKey("KEY"))
        #expect(!FilesManagedModelFile.isCredentialKey("keyHash"))
        #expect(!FilesManagedModelFile.isCredentialKey("key_hash"))

        let valid = Self.sampleFile(provider: "openrouter", email: "FlowDown", keyHash: "0123456789abcdef")
        let validData = try valid.encode()
        #expect(!FilesManagedModelFile.hasCredentialKeys(in: validData))
        if case let .usable(decoded, _) = FilesManagedModelFile(data: validData) {
            #expect(decoded.account.keyHash == "0123456789abcdef")
        } else {
            Issue.record("valid .fdmm with keyHash should be usable")
        }

        var top = try #require(PropertyListSerialization.propertyList(from: validData, format: nil) as? [String: Any])
        top["key"] = "sk-or-v1-secret"
        let topData = try PropertyListSerialization.data(fromPropertyList: top, format: .xml, options: 0)
        #expect(FilesManagedModelFile.hasCredentialKeys(in: topData))
        if case .unusable(keepsKey: true, _, _) = FilesManagedModelFile(data: topData) {
            // expected
        } else {
            Issue.record("expected .unusable(keepsKey: true) for bare key")
        }
        #expect(throws: FilesChangeError.plaintextSecrets) { _ = try FilesManagedModelFile.edited(topData) }

        var nested = try #require(PropertyListSerialization.propertyList(from: validData, format: nil) as? [String: Any])
        var account = try #require(nested["account"] as? [String: Any])
        account["Key"] = "sk-or-v1-nested"
        nested["account"] = account
        let nestedData = try PropertyListSerialization.data(fromPropertyList: nested, format: .xml, options: 0)
        #expect(FilesManagedModelFile.hasCredentialKeys(in: nestedData))
        #expect(throws: FilesChangeError.plaintextSecrets) { _ = try FilesManagedModelFile.edited(nestedData) }
    }

    @Test
    func `future formatVersion yields unusable in FilesManagedModelFile init`() throws {
        let validData = try Self.sampleFile().encode()
        var plist = try #require(PropertyListSerialization.propertyList(from: validData, format: nil) as? [String: Any])
        plist["formatVersion"] = ManagedModelFile.currentFormatVersion + 1
        let futureVersionData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)

        if case .unusable(keepsKey: false, nil, name: nil) = FilesManagedModelFile(data: futureVersionData) {
            // expected
        } else {
            Issue.record("expected .unusable(keepsKey: false, nil, name: nil) for future formatVersion")
        }
        #expect(FilesManagedModelFile.withoutCredentials(futureVersionData) == nil)
        #expect(throws: FilesChangeError.self) { _ = try FilesManagedModelFile.edited(futureVersionData) }
    }

    @Test
    func `FilesRequestArchive isHopeless classifies subscription model payloads accurately`() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("storage-fdmm-hopeless-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let id = "22222222-2222-4222-8222-222222222222"
        let validData = try Self.sampleFile(id: id, provider: "openrouter", keyHash: "abcdef0123456789").encode()

        var secretPlist = try #require(PropertyListSerialization.propertyList(from: validData, format: nil) as? [String: Any])
        secretPlist["access_token"] = "secret"
        let secretData = try PropertyListSerialization.data(fromPropertyList: secretPlist, format: .xml, options: 0)

        let corruptData = Data("not a valid plist <<<".utf8)
        let unknownProviderData = try Self.sampleFile(id: id, provider: "future-vendor").encode()

        var futurePlist = try #require(PropertyListSerialization.propertyList(from: validData, format: nil) as? [String: Any])
        futurePlist["formatVersion"] = ManagedModelFile.currentFormatVersion + 1
        let futureVersionData = try PropertyListSerialization.data(fromPropertyList: futurePlist, format: .xml, options: 0)

        let cases: [(name: String, data: Data, expectedHopeless: Bool)] = [
            ("valid", validData, false),
            ("credential-bearing", secretData, true),
            ("corrupt", corruptData, true),
            ("unknown-provider", unknownProviderData, true),
            ("future-formatVersion", futureVersionData, true),
        ]

        for action in [FilesRequest.Action.editSubscriptionModel, .importSubscriptionModel] {
            for testCase in cases {
                let payloadURL = root.appendingPathComponent("\(action.rawValue)-\(testCase.name).fdmm")
                try testCase.data.write(to: payloadURL)
                let request = FilesRequest(areaId: "area-1", createdMs: 1_766_000_010_000, action: action, path: "\(id).fdmm")
                #expect(
                    FilesRequestArchive.isHopeless(request, payload: payloadURL) == testCase.expectedHopeless,
                    "\(action.rawValue) / \(testCase.name)",
                )
            }
        }
    }

    @Test
    func `FilesRequestArchive refuses overwriting an existing unknown-provider subscription model`() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("storage-fdmm-unknown-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let area = LocalDataArea(rootURL: root.appendingPathComponent("Data", isDirectory: true))
        let requests = FilesRequestStore(folderURL: root.appendingPathComponent("requests", isDirectory: true))
        let secrets = SecretStore()

        let id = "33333333-3333-4333-8333-333333333333"
        let unknownExisting = Self.sampleFile(id: id, provider: "future-vendor", email: "keep@example.com", modifiedMs: 1_766_000_000_000)
        try SmallFileStore.save(unknownExisting, in: area)

        let replacement = Self.sampleFile(id: id, provider: "chatgpt", email: "overwrite@example.com", modifiedMs: 1_766_000_010_000)
        for action in [FilesRequest.Action.editSubscriptionModel, .importSubscriptionModel] {
            let req = try requests.add(
                FilesRequest(areaId: "area-1", createdMs: 1_766_000_020_000, action: action, path: "\(id).fdmm"),
                payload: { try replacement.encode().write(to: $0) },
            )
            #expect(throws: FilesChangeError.self) {
                _ = try FilesRequestArchive.carryOut(req, payload: requests.payloadURL(of: req), in: area, secretStore: secrets)
            }
        }

        let onDisk = try ManagedModelFile.decode(from: Data(contentsOf: SmallFileKind.managedModel.fileURL(in: area, id: id)))
        #expect(onDisk == unknownExisting)
    }

    @Test
    func `FilesCopyState and FilesCopyCatalog decode legacy JSON without subscription fields`() throws {
        let legacyStateJSON = Data(#"{"version":1,"areaId":"area-1","isComplete":true,"refusedModels":{},"unreadableConversations":{}}"#.utf8)
        let state = try JSONDecoder().decode(FilesCopyState.self, from: legacyStateJSON)
        #expect(state.areaId == "area-1" && state.isComplete && state.refusedSubscriptionModels.isEmpty)

        let legacyCatalogJSON = Data(#"{"version":1,"areaId":"area-1","conversations":{},"models":{}}"#.utf8)
        let catalog = try JSONDecoder().decode(FilesCopyCatalog.self, from: legacyCatalogJSON)
        #expect(catalog.areaId == "area-1" && catalog.subscriptionModels.isEmpty)
    }

    @Test
    func `FilesRequestArchive handles edit delete and tombstone-colliding import for subscription models`() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("storage-fdmm-req-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let area = LocalDataArea(rootURL: root.appendingPathComponent("Data", isDirectory: true))
        let requests = FilesRequestStore(folderURL: root.appendingPathComponent("requests", isDirectory: true))
        let secrets = SecretStore()

        let id = "11111111-1111-4111-8111-111111111111"
        let original = Self.sampleFile(id: id, provider: "chatgpt", email: "before@example.com", modifiedMs: 1_766_000_000_000)
        try SmallFileStore.save(original, in: area)

        // 1. Edit
        var updated = original
        updated.account.email = "after@example.com"
        let editReq = try requests.add(
            FilesRequest(areaId: "area-1", createdMs: 1_766_000_010_000, action: .editSubscriptionModel, path: "\(id).fdmm"),
            payload: { try updated.encode().write(to: $0) },
        )
        let editOutcome = try FilesRequestArchive.carryOut(editReq, payload: requests.payloadURL(of: editReq), in: area, secretStore: secrets)
        #expect(editOutcome == .done(path: nil, conversationId: nil))
        let onDisk = try ManagedModelFile.decode(from: Data(contentsOf: SmallFileKind.managedModel.fileURL(in: area, id: id)))
        #expect(onDisk.account.email == "after@example.com")

        // 2. Delete
        let deleteReq = try requests.add(
            FilesRequest(areaId: "area-1", createdMs: 1_766_000_020_000, action: .deleteSubscriptionModel, path: "\(id).fdmm"),
        )
        let deleteOutcome = try FilesRequestArchive.carryOut(deleteReq, payload: requests.payloadURL(of: deleteReq), in: area, secretStore: secrets)
        #expect(deleteOutcome == .done(path: nil, conversationId: nil))
        #expect(SmallFileStore.hasDeletionMarker(id: id, kind: .managedModel, in: area))
        #expect(!FileManager.default.fileExists(atPath: SmallFileKind.managedModel.fileURL(in: area, id: id).path))

        // 3. Re-import with tombstoned id -> assigns fresh id (request.entryId)
        let importReq = try requests.add(
            FilesRequest(areaId: "area-1", createdMs: 1_766_000_030_000, action: .importSubscriptionModel, path: "\(id).fdmm"),
            payload: { try updated.encode().write(to: $0) },
        )
        let importOutcome = try FilesRequestArchive.carryOut(importReq, payload: requests.payloadURL(of: importReq), in: area, secretStore: secrets)
        #expect(importOutcome == .done(path: "\(importReq.entryId).fdmm", conversationId: nil))
        let reimported = try ManagedModelFile.decode(from: Data(contentsOf: SmallFileKind.managedModel.fileURL(in: area, id: importReq.entryId)))
        #expect(reimported.objectId == importReq.entryId)
        #expect(reimported.account.email == "after@example.com")
    }
}
