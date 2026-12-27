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
