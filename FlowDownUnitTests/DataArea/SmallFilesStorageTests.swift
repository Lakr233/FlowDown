import Foundation
import os
import Security
@testable import Storage
import Testing

/// Step 3, commit 5: coordinated small-file storage (`Models/*.fdmodel`, `MCP/*.fdmcp`, `Templates/*.fdtemplate`,
/// `Deleted/<id>.<ext>`), deterministic conflict convergence, corrupt file preservation, tombstones, two-area marker
/// merge, immediate background downloads, and iCloud Keychain secrets store (`SecretStore` + `LocalSecretFailures`).
/// Every test ends with `DataAreaSandbox.finish`.
@Suite(.serialized, .globalAppState)
struct SmallFilesStorageTests {
    typealias F = DataAreaFixtures
    typealias Sandbox = DataAreaSandbox

    private static func makeArea(
        _ sandbox: Sandbox,
        iCloud: Bool = false,
        versions: any DataAreaVersionProvider = FakeVersionProvider(),
        downloads: DataAreaNotes<String>? = nil,
    ) throws -> any DataArea {
        let area: any DataArea
        if iCloud {
            area = ICloudDataArea(
                rootURL: sandbox.container.appendingPathComponent("FlowDown", isDirectory: true),
                identity: DataAreaChooser.identity(token: Sandbox.tokenA),
                versions: versions,
                download: { url in downloads?.add(url.lastPathComponent) },
            )
        } else {
            area = LocalDataArea(rootURL: sandbox.directories.localData, versions: versions)
        }
        try sandbox.directories.prepare()
        for folder in [area.conversationsURL, area.deletedURL, area.modelsURL, area.mcpURL, area.templatesURL] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        sandbox.register(area)
        DataAreaRegistry.registerLocalState(sandbox.directories.local, forConversationsRoot: area.conversationsURL)
        return area
    }

    // MARK: 1. Round-Trip, Secret Separation, And Legacy Compatibility

    @Test
    func `fdmodel, fdmcp, and fdtemplate round-trip all columns, strip secrets and runtime status, and read legacy exports`() throws {
        try Sandbox.with("small-files-roundtrip") { sandbox in
            let area = try Self.makeArea(sandbox)
            let backend = FakeKeychainBackend()
            let secrets = SecretStore(backend: backend)

            // 1. .fdmodel — all 17 columns + modifiedMs + hasSecret, empty objectId repaired, secrets stripped on disk.
            let created = Date(timeIntervalSince1970: 1_735_000_123)
            let modified = Date(timeIntervalSince1970: 1_735_000_456)
            let model = CloudModel(
                deviceId: "device-alpha",
                objectId: "",
                model_identifier: "openai/gpt-4.1",
                model_list_endpoint: "$INFERENCE_ENDPOINT$/../../models",
                creation: created,
                endpoint: "https://api.example.invalid/v1/chat/completions",
                token: "unit-secret-token-01",
                headers: ["X-Custom-Key": "custom-secret-val", "X-Title": "FlowDown"],
                bodyFields: #"{"temperature":0.3,"reasoning":{"effort":"medium"}}"#,
                context: .long_200k,
                capabilities: [.visual, .tool, .developerRole, .preservedThinking],
                comment: "Production model",
                name: "Primary GPT",
                response_format: .responses,
            )
            model.update(\.removed, to: true)
            model.markModified(modified)

            let modelFile = CloudModelFile(cloudModel: model, modifiedMs: 1_735_000_456_789, stripSecrets: true)
            #expect(!model.objectId.isEmpty && modelFile.objectId == model.objectId, "empty objectId repaired before saving")
            #expect(modelFile.token.isEmpty && modelFile.headers.isEmpty && modelFile.removed == false)
            #expect(modelFile.bodyFields == model.bodyFields && modelFile.hasSecret == true && modelFile.modifiedMs == 1_735_000_456_789)

            try secrets.writeModelSecret(ModelSecret(token: model.token, headers: model.headers), for: model.objectId)
            try SmallFileStore.save(modelFile, in: area)

            let rawModelBytes = try DataAreaFiles.read(SmallFileKind.model.fileURL(in: area, id: model.objectId))
            let rawModelText = String(decoding: rawModelBytes, as: UTF8.self)
            #expect(rawModelText.contains("<?xml"), "XML plist format")
            #expect(!rawModelText.contains("unit-secret-token-01") && !rawModelText.contains("custom-secret-val"))
            #expect(rawModelText.contains("reasoning"), "bodyFields remain in data-area file")
            // Verify 5.x compatibility: older CloudModel decoder ignores modifiedMs and hasSecret cleanly.
            let decodedLegacy = try PropertyListDecoder().decode(CloudModel.self, from: rawModelBytes)
            #expect(decodedLegacy.objectId == model.objectId && decodedLegacy.token.isEmpty && decodedLegacy.headers.isEmpty)

            let loadedModels = SmallFileStore.loadAll(CloudModelFile.self, in: area)
            #expect(loadedModels.items.count == 1 && loadedModels.unreadableFiles.isEmpty)
            let loadedModelFile = try #require(loadedModels.items.first)
            let hydratedModel = loadedModelFile.makeCloudModel(secret: secrets.readModelSecret(for: loadedModelFile.objectId))
            #expect(hydratedModel.objectId == model.objectId)
            #expect(hydratedModel.deviceId == "device-alpha")
            #expect(hydratedModel.model_identifier == "openai/gpt-4.1")
            #expect(hydratedModel.model_list_endpoint == "$INFERENCE_ENDPOINT$/../../models")
            #expect(Int(hydratedModel.creation.timeIntervalSince1970) == Int(created.timeIntervalSince1970))
            #expect(Int(hydratedModel.modified.timeIntervalSince1970) == Int(modified.timeIntervalSince1970))
            #expect(hydratedModel.removed == false)
            #expect(hydratedModel.endpoint == "https://api.example.invalid/v1/chat/completions")
            #expect(hydratedModel.token == "unit-secret-token-01")
            #expect(hydratedModel.headers == ["X-Custom-Key": "custom-secret-val", "X-Title": "FlowDown"])
            #expect(hydratedModel.bodyFields == model.bodyFields)
            #expect(hydratedModel.capabilities == [.visual, .tool, .developerRole, .preservedThinking])
            #expect(hydratedModel.context == .long_200k)
            #expect(hydratedModel.response_format == .responses)
            #expect(hydratedModel.comment == "Production model" && hydratedModel.name == "Primary GPT")
            #expect(loadedModelFile.modifiedMs == 1_735_000_456_789 && loadedModelFile.hasSecret == true)

            // 2. .fdmcp — all columns + modifiedMs + hasSecret, strips header & runtime status.
            let server = ModelContextServer(
                name: "Docs MCP",
                comment: "Internal search",
                type: .http,
                endpoint: "https://mcp.example.invalid/mcp",
                header: #"{"Authorization":"Bearer mcp-unit-secret-02"}"#,
                timeout: 45,
                isEnabled: true,
                toolsEnabled: .init(value: ["search": true, "delete": false]),
                resourcesEnabled: .init(value: ["docs": true]),
                templateEnabled: .init(value: ["brief": true]),
                lastConnected: Date(timeIntervalSince1970: 1_735_001_000),
                connectionStatus: .connected,
                capabilities: .init(["tools", "resources"]),
            )
            server.objectId = ""
            server.deviceId = "device-beta"
            server.creation = created
            server.modified = modified
            server.removed = true

            let mcpFile = MCPServerFile(server: server, modifiedMs: 1_735_000_456_999, stripSecrets: true)
            #expect(!server.objectId.isEmpty && mcpFile.objectId == server.objectId)
            #expect(mcpFile.header.isEmpty && mcpFile.lastConnected == nil && mcpFile.connectionStatus == .disconnected && mcpFile.removed == false)
            #expect(mcpFile.hasSecret == true && mcpFile.modifiedMs == 1_735_000_456_999)

            try secrets.writeMCPHeader(server.header, for: server.objectId)
            try SmallFileStore.save(mcpFile, in: area)

            let rawMCPBytes = try DataAreaFiles.read(SmallFileKind.mcp.fileURL(in: area, id: server.objectId))
            let rawMCPText = String(decoding: rawMCPBytes, as: UTF8.self)
            #expect(rawMCPText.contains("<?xml"))
            #expect(!rawMCPText.contains("mcp-unit-secret-02"))
            let decodedLegacyMCP = try PropertyListDecoder().decode(ModelContextServer.self, from: rawMCPBytes)
            #expect(decodedLegacyMCP.objectId == server.objectId && decodedLegacyMCP.header.isEmpty && decodedLegacyMCP.lastConnected == nil && decodedLegacyMCP.connectionStatus == .disconnected)

            let loadedMCPs = SmallFileStore.loadAll(MCPServerFile.self, in: area)
            #expect(loadedMCPs.items.count == 1 && loadedMCPs.unreadableFiles.isEmpty)
            let loadedMCPFile = try #require(loadedMCPs.items.first)
            let hydratedMCP = loadedMCPFile.makeServer(header: secrets.readMCPHeader(for: loadedMCPFile.objectId))
            #expect(hydratedMCP.objectId == server.objectId && hydratedMCP.deviceId == "device-beta")
            #expect(hydratedMCP.name == "Docs MCP" && hydratedMCP.comment == "Internal search")
            #expect(hydratedMCP.endpoint == "https://mcp.example.invalid/mcp" && hydratedMCP.timeout == 45)
            #expect(hydratedMCP.header == #"{"Authorization":"Bearer mcp-unit-secret-02"}"#)
            #expect(hydratedMCP.toolsEnabled == server.toolsEnabled && hydratedMCP.resourcesEnabled == server.resourcesEnabled && hydratedMCP.templateEnabled == server.templateEnabled)
            #expect(hydratedMCP.capabilities == .init(["tools", "resources"]))
            #expect(hydratedMCP.lastConnected == nil && hydratedMCP.connectionStatus == .disconnected)
            #expect(loadedMCPFile.modifiedMs == 1_735_000_456_999 && loadedMCPFile.hasSecret == true)

            // 3. .fdtemplate — full round-trip + legacy 5-field plist import compatibility.
            let templateId = UUID()
            let templateFile = ChatTemplateFile(
                id: templateId,
                name: "Code Reviewer",
                avatar: Data([0x89, 0x50, 0x4E, 0x47]),
                prompt: "Review for clarity and bugs.",
                inheritApplicationPrompt: false,
                deviceId: "device-gamma",
                sortIndex: 3,
                creation: created,
                modified: modified,
                modifiedMs: 1_735_000_456_321,
            )
            try SmallFileStore.save(templateFile, in: area)
            let loadedTemplates = SmallFileStore.loadAll(ChatTemplateFile.self, in: area)
            #expect(loadedTemplates.items.count == 1 && loadedTemplates.unreadableFiles.isEmpty)
            let roundTrippedTemplate = try #require(loadedTemplates.items.first)
            #expect(roundTrippedTemplate.id == templateId && roundTrippedTemplate.name == "Code Reviewer")
            #expect(roundTrippedTemplate.avatar == Data([0x89, 0x50, 0x4E, 0x47]) && roundTrippedTemplate.prompt == "Review for clarity and bugs.")
            #expect(roundTrippedTemplate.inheritApplicationPrompt == false && roundTrippedTemplate.deviceId == "device-gamma")
            #expect(roundTrippedTemplate.sortIndex == 3 && roundTrippedTemplate.modifiedMs == 1_735_000_456_321)

            // Legacy .fdtemplate missing all 5 optional fields decodes cleanly.
            struct LegacyTemplateExport: Encodable {
                var id: UUID
                var name: String
                var avatar: Data
                var prompt: String
                var inheritApplicationPrompt: Bool
            }
            let legacyId = UUID()
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .xml
            let legacyData = try encoder.encode(LegacyTemplateExport(
                id: legacyId, name: "Legacy 5.x", avatar: Data([1, 2, 3]), prompt: "Help me.", inheritApplicationPrompt: true,
            ))
            let decodedLegacyTemplate = try ChatTemplateFile.decode(from: legacyData)
            #expect(decodedLegacyTemplate.id == legacyId && decodedLegacyTemplate.name == "Legacy 5.x")
            #expect(decodedLegacyTemplate.deviceId == nil && decodedLegacyTemplate.sortIndex == nil && decodedLegacyTemplate.creation == nil && decodedLegacyTemplate.modified == nil && decodedLegacyTemplate.modifiedMs == nil)
        }
    }

    // MARK: 2. Deterministic Conflict Convergence & Corrupt File Preservation (All 3 Types)

    @Test
    func `conflicts converge deterministically across modifiedMs, tied bytes in all 2- and 3-version orders, and corrupt files`() throws {
        // Test every permutation of [v0, v1] (2!) and [v0, v1, v2] (3! = 6) for ALL 3 file kinds!
        func assertConvergence<T: SmallFilePayload>(
            label: String,
            older: T,
            newer: T,
            tiedVersions: [T],
            id: String,
        ) throws {
            // A. Higher modifiedMs wins and conflict versions are removed inside a coordinated write.
            try Sandbox.with("conflict-ms-\(label)") { sandbox in
                let versions = FakeVersionProvider()
                let area = try Self.makeArea(sandbox, versions: versions)
                let fileURL = T.kind.fileURL(in: area, id: id)
                try SmallFileStore.save(older, in: area)
                let newerURL = sandbox.folder.appendingPathComponent("newer-\(label).plist")
                try newer.encode().write(to: newerURL)
                versions.add(DataAreaConflictVersion(id: "newer", url: newerURL, modificationDate: nil, savingComputer: "Mac"), of: fileURL)

                let loaded = SmallFileStore.loadAll(T.self, in: area)
                #expect(loaded.items == [newer] && loaded.unreadableFiles.isEmpty)
                #expect(area.conflictVersions(of: fileURL).isEmpty)
                #expect(versions.removedInsideCoordinatedWrites == [true])
                #expect(try DataAreaFiles.read(fileURL) == newer.encode())
            }

            // B. Equal modifiedMs + different bytes: all 2-version orders and all 6 3-version orders converge identically!
            let twoOrders: [[Int]] = [[0, 1], [1, 0]]
            let threeOrders: [[Int]] = [
                [0, 1, 2], [0, 2, 1], [1, 0, 2],
                [1, 2, 0], [2, 0, 1], [2, 1, 0],
            ]
            for orders in [twoOrders, threeOrders] {
                var results: [Data] = []
                for order in orders {
                    try Sandbox.with("conflict-order-\(label)-\(order.map(String.init).joined())") { sandbox in
                        let versions = FakeVersionProvider()
                        let area = try Self.makeArea(sandbox, versions: versions)
                        let fileURL = T.kind.fileURL(in: area, id: id)
                        try SmallFileStore.save(tiedVersions[order[0]], in: area)
                        for idx in order.dropFirst() {
                            let conflictURL = sandbox.folder.appendingPathComponent("v-\(idx).plist")
                            try tiedVersions[idx].encode().write(to: conflictURL)
                            versions.add(DataAreaConflictVersion(id: "v\(idx)", url: conflictURL, modificationDate: nil, savingComputer: "Dev\(idx)"), of: fileURL)
                        }
                        let loaded = SmallFileStore.loadAll(T.self, in: area)
                        #expect(loaded.items.count == 1 && loaded.unreadableFiles.isEmpty)
                        #expect(area.conflictVersions(of: fileURL).isEmpty)
                        #expect(versions.removedInsideCoordinatedWrites == [true])
                        results.append(try DataAreaFiles.read(fileURL))
                    }
                }
                let expected = try #require(results.first)
                for candidate in results {
                    #expect(candidate == expected, "\(label) conflict convergence must be identical across every version order")
                }
            }

            // C. Corrupt current file with a valid conflict version recovers cleanly.
            try Sandbox.with("conflict-corrupt-recover-\(label)") { sandbox in
                let versions = FakeVersionProvider()
                let area = try Self.makeArea(sandbox, versions: versions)
                let fileURL = T.kind.fileURL(in: area, id: id)
                try DataAreaFiles.writeSmallFile(Data("<<<not a plist>>>".utf8), to: fileURL)
                let validURL = sandbox.folder.appendingPathComponent("valid-\(label).plist")
                try newer.encode().write(to: validURL)
                versions.add(DataAreaConflictVersion(id: "valid", url: validURL, modificationDate: nil, savingComputer: "iPad"), of: fileURL)

                let loaded = SmallFileStore.loadAll(T.self, in: area)
                #expect(loaded.items == [newer] && loaded.unreadableFiles.isEmpty)
                #expect(area.conflictVersions(of: fileURL).isEmpty)
                #expect(try DataAreaFiles.read(fileURL) == newer.encode())
            }

            // D. Corrupt current file with NO valid version is NEVER overwritten or deleted and increments unreadableFiles.
            try Sandbox.with("conflict-corrupt-untouched-\(label)") { sandbox in
                let versions = FakeVersionProvider()
                let area = try Self.makeArea(sandbox, versions: versions)
                let fileURL = T.kind.fileURL(in: area, id: id)
                let corruptBytes = Data("corrupt-raw-bytes-\(label)".utf8)
                try DataAreaFiles.writeSmallFile(corruptBytes, to: fileURL)
                let badConflictURL = sandbox.folder.appendingPathComponent("bad-conflict-\(label).plist")
                try Data("also-corrupt".utf8).write(to: badConflictURL)
                versions.add(DataAreaConflictVersion(id: "bad", url: badConflictURL, modificationDate: nil, savingComputer: "iPhone"), of: fileURL)

                let loaded = SmallFileStore.loadAll(T.self, in: area)
                #expect(loaded.items.isEmpty)
                #expect(loaded.unreadableFiles == [T.kind.fileName(for: id)])
                #expect(try DataAreaFiles.read(fileURL) == corruptBytes, "corrupt file with no valid version must remain untouched")
                #expect(area.conflictVersions(of: fileURL).count == 1, "conflict version left untouched when none is valid")
            }
        }

        let ts = Date(timeIntervalSince1970: 1_735_000_000)

        // 1. CloudModelFile
        let modelId = UUID().uuidString
        try assertConvergence(
            label: "model",
            older: CloudModelFile(objectId: modelId, deviceId: "d1", model_identifier: "m-old", model_list_endpoint: "", creation: ts, modified: ts, endpoint: "https://a.invalid", modifiedMs: 1000, hasSecret: false),
            newer: CloudModelFile(objectId: modelId, deviceId: "d2", model_identifier: "m-new", model_list_endpoint: "", creation: ts, modified: ts, endpoint: "https://b.invalid", modifiedMs: 2000, hasSecret: false),
            tiedVersions: [
                CloudModelFile(objectId: modelId, deviceId: "d1", model_identifier: "alpha", model_list_endpoint: "", creation: ts, modified: ts, endpoint: "https://a.invalid", modifiedMs: 5000, hasSecret: false),
                CloudModelFile(objectId: modelId, deviceId: "d2", model_identifier: "bravo", model_list_endpoint: "", creation: ts, modified: ts, endpoint: "https://b.invalid", modifiedMs: 5000, hasSecret: false),
                CloudModelFile(objectId: modelId, deviceId: "d3", model_identifier: "charlie", model_list_endpoint: "", creation: ts, modified: ts, endpoint: "https://c.invalid", modifiedMs: 5000, hasSecret: false),
            ],
            id: modelId,
        )

        // 2. MCPServerFile
        let mcpId = UUID().uuidString
        try assertConvergence(
            label: "mcp",
            older: MCPServerFile(objectId: mcpId, deviceId: "d1", name: "old", endpoint: "https://a.invalid/mcp", creation: ts, modified: ts, modifiedMs: 1000, hasSecret: false),
            newer: MCPServerFile(objectId: mcpId, deviceId: "d2", name: "new", endpoint: "https://b.invalid/mcp", creation: ts, modified: ts, modifiedMs: 2000, hasSecret: false),
            tiedVersions: [
                MCPServerFile(objectId: mcpId, deviceId: "d1", name: "alpha", endpoint: "https://a.invalid/mcp", creation: ts, modified: ts, modifiedMs: 5000, hasSecret: false),
                MCPServerFile(objectId: mcpId, deviceId: "d2", name: "bravo", endpoint: "https://b.invalid/mcp", creation: ts, modified: ts, modifiedMs: 5000, hasSecret: false),
                MCPServerFile(objectId: mcpId, deviceId: "d3", name: "charlie", endpoint: "https://c.invalid/mcp", creation: ts, modified: ts, modifiedMs: 5000, hasSecret: false),
            ],
            id: mcpId,
        )

        // 3. ChatTemplateFile
        let templateId = UUID()
        try assertConvergence(
            label: "template",
            older: ChatTemplateFile(id: templateId, name: "old", avatar: Data([1]), prompt: "p1", inheritApplicationPrompt: true, deviceId: "d1", sortIndex: 0, creation: ts, modified: ts, modifiedMs: 1000),
            newer: ChatTemplateFile(id: templateId, name: "new", avatar: Data([2]), prompt: "p2", inheritApplicationPrompt: false, deviceId: "d2", sortIndex: 1, creation: ts, modified: ts, modifiedMs: 2000),
            tiedVersions: [
                ChatTemplateFile(id: templateId, name: "alpha", avatar: Data([1]), prompt: "pa", inheritApplicationPrompt: true, deviceId: "d1", sortIndex: 0, creation: ts, modified: ts, modifiedMs: 5000),
                ChatTemplateFile(id: templateId, name: "bravo", avatar: Data([2]), prompt: "pb", inheritApplicationPrompt: true, deviceId: "d2", sortIndex: 1, creation: ts, modified: ts, modifiedMs: 5000),
                ChatTemplateFile(id: templateId, name: "charlie", avatar: Data([3]), prompt: "pc", inheritApplicationPrompt: true, deviceId: "d3", sortIndex: 2, creation: ts, modified: ts, modifiedMs: 5000),
            ],
            id: templateId.uuidString,
        )
    }

    // MARK: 3. Tombstones, Placeholders, Immediate Downloads, And Two-Area Marker Merge

    @Test
    func `tombstones always win, placeholders stay untouched with immediate download, and two-area merge is symmetric`() throws {
        try Sandbox.with("small-files-tombstones") { sandboxA in
            try Sandbox.with("small-files-tombstones-b") { sandboxB in
                let downloadsA = DataAreaNotes<String>()
                let areaA = try Self.makeArea(sandboxA, iCloud: true, downloads: downloadsA)
                let areaB = try Self.makeArea(sandboxB, iCloud: false)
                let backend = FakeKeychainBackend()
                let secrets = SecretStore(backend: backend)

                let ts = Date(timeIntervalSince1970: 1_735_000_000)
                let modelId = UUID().uuidString
                let mcpId = UUID().uuidString
                let templateId = UUID()

                let modelFile = CloudModelFile(objectId: modelId, deviceId: "d", model_identifier: "m1", model_list_endpoint: "", creation: ts, modified: ts, endpoint: "https://m.invalid", modifiedMs: 1000, hasSecret: true)
                let mcpFile = MCPServerFile(objectId: mcpId, deviceId: "d", name: "s1", endpoint: "https://s.invalid", creation: ts, modified: ts, modifiedMs: 1000, hasSecret: true)
                let templateFile = ChatTemplateFile(id: templateId, name: "t1", avatar: Data([1]), prompt: "p", inheritApplicationPrompt: true, deviceId: "d", sortIndex: 0, creation: ts, modified: ts, modifiedMs: 1000)

                try secrets.writeModelSecret(ModelSecret(token: "del-model-tok", headers: [:]), for: modelId)
                try secrets.writeMCPHeader("Bearer del-mcp-hdr", for: mcpId)
                try LocalSecretFailures.recordFailure(kind: .model, id: modelId, in: LocalSecretFailures.fileURL(for: areaA))

                try SmallFileStore.save(modelFile, in: areaA)
                try SmallFileStore.save(mcpFile, in: areaA)
                try SmallFileStore.save(templateFile, in: areaA)

                // Delete writes marker, removes file, deletes Keychain item, and clears local secret failure.
                try SmallFileStore.delete(id: modelId, kind: .model, in: areaA, secretStore: secrets)
                try SmallFileStore.delete(id: mcpId, kind: .mcp, in: areaA, secretStore: secrets)
                #expect(F.exists(SmallFileKind.model.markerURL(in: areaA, id: modelId)))
                #expect(!F.exists(SmallFileKind.model.fileURL(in: areaA, id: modelId)))
                #expect(secrets.readModelSecret(for: modelId) == nil)
                #expect(!LocalSecretFailures.hasFailure(kind: .model, id: modelId, in: LocalSecretFailures.fileURL(for: areaA)))
                #expect(F.exists(SmallFileKind.mcp.markerURL(in: areaA, id: mcpId)))
                #expect(!F.exists(SmallFileKind.mcp.fileURL(in: areaA, id: mcpId)))
                #expect(secrets.readMCPHeader(for: mcpId) == nil)

                // Small-file markers in Deleted/ do NOT pollute conversation markers or conversation scanner!
                #expect(ConversationDeletion.markers(in: areaA.deletedURL).isEmpty)
                let convScan = LocalDirectoryPackageScanner.scanDirectories(conversationsURL: areaA.conversationsURL, deletedURL: areaA.deletedURL)
                #expect(convScan.deletedIds.isEmpty && convScan.undownloadedDeletedIds.isEmpty)

                // Tombstone ALWAYS wins: saving over a marked id throws .deleted, and a late-synced file is removed on load!
                #expect(throws: SmallFileStoreError.deleted(kind: .model, id: modelId)) {
                    try SmallFileStore.save(modelFile, in: areaA)
                }
                let lateModelFile = CloudModelFile(objectId: modelId, deviceId: "d2", model_identifier: "resurrect-attempt", model_list_endpoint: "", creation: ts, modified: ts, endpoint: "https://m.invalid", modifiedMs: 99_999_999, hasSecret: false)
                try DataAreaFiles.writeSmallFile(lateModelFile.encode(), to: SmallFileKind.model.fileURL(in: areaA, id: modelId))
                let reloadedAfterLate = SmallFileStore.loadAll(CloudModelFile.self, in: areaA)
                #expect(reloadedAfterLate.items.isEmpty && reloadedAfterLate.deletedIds.contains(modelId.lowercased()))
                #expect(!F.exists(SmallFileKind.model.fileURL(in: areaA, id: modelId)), "late-synced deleted small file removed")

                // Not-downloaded .icloud placeholders: unmarked ones trigger immediate download; marked ones are NEVER deleted!
                let pendingModelId = UUID().uuidString
                let pendingModelURL = SmallFileKind.model.fileURL(in: areaA, id: pendingModelId)
                let pendingModelPlaceholder = try F.placeholder(for: pendingModelURL)
                let deletedPlaceholderModelId = UUID().uuidString
                let deletedPlaceholderModelURL = SmallFileKind.model.fileURL(in: areaA, id: deletedPlaceholderModelId)
                let deletedPlaceholder = try F.placeholder(for: deletedPlaceholderModelURL)
                try DataAreaFiles.writeSmallFile(Data(), to: SmallFileKind.model.markerURL(in: areaA, id: deletedPlaceholderModelId))

                let loadedWithPlaceholders = SmallFileStore.loadAll(CloudModelFile.self, in: areaA)
                #expect(loadedWithPlaceholders.downloadingFiles == [SmallFileKind.model.fileName(for: pendingModelId)])
                #expect(downloadsA.all.contains(SmallFileKind.model.fileName(for: pendingModelId)), "small file download requested immediately")
                #expect(F.exists(pendingModelPlaceholder) && F.exists(deletedPlaceholder), ".icloud placeholders are NEVER deleted")

                // Two-area marker merge (Local <-> iCloud): merges markers both ways for .fdmodel, .fdmcp, .fdtemplate!
                try SmallFileStore.save(modelFile, in: areaB) // exists in B, deleted in A -> must be removed in B!
                try SmallFileStore.save(mcpFile, in: areaB)   // exists in B, deleted in A -> must be removed in B!
                try SmallFileStore.delete(id: templateId.uuidString, kind: .template, in: areaB) // deleted in B, exists in A -> must be removed in A!

                let merge = try SmallFileStore.mergeSmallFileMarkers(of: areaA, and: areaB)
                #expect(merge.writtenFirst == [SmallFileKind.template.fileName(for: templateId.uuidString)])
                #expect(Set(merge.writtenSecond).isSuperset(of: [
                    SmallFileKind.model.fileName(for: modelId),
                    SmallFileKind.mcp.fileName(for: mcpId),
                ]))
                #expect(!F.exists(SmallFileKind.model.fileURL(in: areaB, id: modelId)), "deleted model removed in B")
                #expect(!F.exists(SmallFileKind.mcp.fileURL(in: areaB, id: mcpId)), "deleted mcp removed in B")
                #expect(!F.exists(SmallFileKind.template.fileURL(in: areaA, id: templateId.uuidString)), "deleted template removed in A")
                #expect(F.exists(deletedPlaceholder), "placeholder untouched by two-area merge")

                // Idempotence: second merge writes nothing.
                let mergeAgain = try SmallFileStore.mergeSmallFileMarkers(of: areaA, and: areaB)
                #expect(mergeAgain.writtenFirst.isEmpty && mergeAgain.writtenSecond.isEmpty && mergeAgain.removedFiles.isEmpty)
            }
        }
    }

    // MARK: 4. Keychain Store Attributes, Developer ID Fallback, Clear-All Isolation, And Ubiquitous Scanner Parsing

    @Test
    func `SecretStore enforces AfterFirstUnlock sync attributes, falls back locally on entitlement error, and clearAll isolates services`() throws {
        try Sandbox.with("small-files-keychain") { sandbox in
            let area = try Self.makeArea(sandbox, iCloud: true)
            let backend = FakeKeychainBackend()
            let secrets = SecretStore(backend: backend)

            // 1. Synchronizable write with kSecAttrAccessibleAfterFirstUnlock.
            try secrets.writeModelSecret(ModelSecret(token: "sync-token-1", headers: ["X-Key": "val1"]), for: "model-1")
            try secrets.writeMCPHeader(#"{"Authorization":"Bearer sync-mcp-1"}"#, for: "mcp-1")

            let storedModel = try #require(backend.storedItem(service: SecretStore.modelSecretService, account: "model-1", synchronizable: true))
            #expect(storedModel.accessible == (kSecAttrAccessibleAfterFirstUnlock as String))
            #expect(backend.storedItem(service: SecretStore.modelSecretService, account: "model-1", synchronizable: false) == nil)
            let storedMCP = try #require(backend.storedItem(service: SecretStore.mcpHeaderService, account: "mcp-1", synchronizable: true))
            #expect(storedMCP.accessible == (kSecAttrAccessibleAfterFirstUnlock as String))

            // 2. Developer ID Mac fallback: errSecMissingEntitlement (-34018) falls back cleanly to local Keychain.
            backend.syncEntitlementError = errSecMissingEntitlement
            try secrets.writeModelSecret(ModelSecret(token: "local-fallback-token", headers: [:]), for: "model-local")
            try secrets.writeMCPHeader("Bearer local-fallback-mcp", for: "mcp-local")

            let localModel = try #require(backend.storedItem(service: SecretStore.modelSecretService, account: "model-local", synchronizable: false))
            #expect(localModel.accessible == (kSecAttrAccessibleAfterFirstUnlock as String))
            #expect(secrets.readModelSecret(for: "model-local") == ModelSecret(token: "local-fallback-token", headers: [:]))
            #expect(secrets.readMCPHeader(for: "mcp-local") == "Bearer local-fallback-mcp")

            // When sync entitlement works again, reads still find local fallback until replaced, and new sync write cleans local fallback.
            backend.syncEntitlementError = nil
            #expect(secrets.readModelSecret(for: "model-local")?.token == "local-fallback-token")
            try secrets.writeModelSecret(ModelSecret(token: "upgraded-sync-token", headers: [:]), for: "model-local")
            #expect(backend.storedItem(service: SecretStore.modelSecretService, account: "model-local", synchronizable: true) != nil)
            #expect(backend.storedItem(service: SecretStore.modelSecretService, account: "model-local", synchronizable: false) == nil)

            // 3. Clear-all helper wipes both FlowDown services (sync + local) while leaving unrelated services (MCPOAuthStore) untouched!
            backend.setRaw(Data("local-leftover".utf8), service: SecretStore.modelSecretService, account: "stale-local", synchronizable: false)
            backend.setRaw(Data("oauth-refresh-token".utf8), service: "wiki.qaq.flow.mcp-oauth", account: "server-1/tokens", synchronizable: false)

            try secrets.clearAllFlowDownSecrets()
            #expect(backend.allEntries(forService: SecretStore.modelSecretService).isEmpty)
            #expect(backend.allEntries(forService: SecretStore.mcpHeaderService).isEmpty)
            let untouchedOAuth = try #require(backend.storedItem(service: "wiki.qaq.flow.mcp-oauth", account: "server-1/tokens", synchronizable: false))
            #expect(untouchedOAuth.data == Data("oauth-refresh-token".utf8), "unrelated Keychain services must never be touched")

            // 4. LocalSecretFailures stays strictly in Local/ (never in data area) and recovers from corrupt JSON.
            let failureFile = LocalSecretFailures.fileURL(for: area)
            #expect(failureFile.path.hasPrefix(sandbox.directories.local.path))
            #expect(!area.contains(failureFile))
            try LocalSecretFailures.recordFailure(kind: .model, id: "m-fail", in: failureFile)
            #expect(LocalSecretFailures.hasFailure(kind: .model, id: "m-fail", in: failureFile))
            try LocalSecretFailures.clearFailure(kind: .model, id: "m-fail", in: failureFile)
            #expect(!LocalSecretFailures.hasFailure(kind: .model, id: "m-fail", in: failureFile))
            try Data("{broken json".utf8).write(to: failureFile)
            #expect(LocalSecretFailures.all(in: failureFile).isEmpty)
            let aside = try FileManager.default.contentsOfDirectory(atPath: sandbox.directories.local.path).filter { $0.hasPrefix("secret-failures.json.corrupt-") }
            #expect(aside.count == 1)

            // 5. UbiquitousSmallFileScanner pure item parsing & immediate download targeting.
            let items: [UbiquitousMetadataPackageScanner.MetadataItemSnapshot] = [
                .init(url: area.modelsURL.appendingPathComponent(".m1.fdmodel.icloud"), downloadingStatus: NSMetadataUbiquitousItemDownloadingStatusNotDownloaded),
                .init(url: area.mcpURL.appendingPathComponent("s1.fdmcp"), downloadingStatus: NSMetadataUbiquitousItemDownloadingStatusCurrent),
                .init(url: area.deletedURL.appendingPathComponent(".t1.fdtemplate.icloud"), downloadingStatus: NSMetadataUbiquitousItemDownloadingStatusNotDownloaded),
                .init(url: area.deletedURL.appendingPathComponent("conv-only-marker"), downloadingStatus: NSMetadataUbiquitousItemDownloadingStatusCurrent),
            ]
            let parsed = UbiquitousSmallFileScanner.parseItems(items, in: area)
            #expect(parsed.affectedKinds == [.model, .mcp, .template])
            #expect(parsed.notDownloadedURLs.map(\.lastPathComponent).sorted() == ["m1.fdmodel", "t1.fdtemplate"])
        }
    }

    // MARK: 5. SystemKeychainBackend Legacy macOS deleteAll Loop And Fallback Status Matrix

    /// Thread-safe simulated macOS Keychain where Data Protection queries fail with a configurable status and
    /// legacy file-based Keychain deletes at most ONE matching item per `SecItemDelete` call (matching real macOS).
    private final class SimulatedLegacyMacKeychain: @unchecked Sendable {
        private struct State {
            var dpError: OSStatus
            var legacyItems: [String: [String: Data]] = [:]
            var dpCalls = 0
            var legacyDeleteCalls = 0
            var sawMatchLimitOnDelete = false
        }

        private let state: OSAllocatedUnfairLock<State>

        init(dpError: OSStatus = errSecMissingEntitlement) {
            state = OSAllocatedUnfairLock(initialState: State(dpError: dpError))
        }

        var legacyDeleteCalls: Int { state.withLock { $0.legacyDeleteCalls } }
        var sawMatchLimitOnDelete: Bool { state.withLock { $0.sawMatchLimitOnDelete } }

        func count(service: String) -> Int {
            state.withLock { $0.legacyItems[service]?.count ?? 0 }
        }

        func storedData(service: String, account: String) -> Data? {
            state.withLock { $0.legacyItems[service]?[account] }
        }

        func makeOps() -> SystemKeychainBackend.Ops {
            SystemKeychainBackend.Ops(
                copyMatching: { [self] query, result in
                    let dict = query as? [String: Any] ?? [:]
                    let isDP = (dict[kSecUseDataProtectionKeychain as String] as? Bool) == true
                    let isSync = (dict[kSecAttrSynchronizable as String] as? Bool) == true
                    let service = dict[kSecAttrService as String] as? String ?? ""
                    let account = dict[kSecAttrAccount as String] as? String ?? ""
                    return state.withLock { s in
                        if isDP || isSync {
                            s.dpCalls += 1
                            return s.dpError
                        }
                        guard let data = s.legacyItems[service]?[account] else {
                            return errSecItemNotFound
                        }
                        result?.pointee = data as CFData
                        return errSecSuccess
                    }
                },
                update: { [self] query, attributes in
                    let dict = query as? [String: Any] ?? [:]
                    let attrs = attributes as? [String: Any] ?? [:]
                    let isDP = (dict[kSecUseDataProtectionKeychain as String] as? Bool) == true
                    let isSync = (dict[kSecAttrSynchronizable as String] as? Bool) == true
                    let service = dict[kSecAttrService as String] as? String ?? ""
                    let account = dict[kSecAttrAccount as String] as? String ?? ""
                    return state.withLock { s in
                        if isDP || isSync {
                            s.dpCalls += 1
                            return s.dpError
                        }
                        guard s.legacyItems[service]?[account] != nil, let data = attrs[kSecValueData as String] as? Data else {
                            return errSecItemNotFound
                        }
                        s.legacyItems[service, default: [:]][account] = data
                        return errSecSuccess
                    }
                },
                add: { [self] query, _ in
                    let dict = query as? [String: Any] ?? [:]
                    let isDP = (dict[kSecUseDataProtectionKeychain as String] as? Bool) == true
                    let isSync = (dict[kSecAttrSynchronizable as String] as? Bool) == true
                    let service = dict[kSecAttrService as String] as? String ?? ""
                    let account = dict[kSecAttrAccount as String] as? String ?? ""
                    return state.withLock { s in
                        if isDP || isSync {
                            s.dpCalls += 1
                            return s.dpError
                        }
                        guard let data = dict[kSecValueData as String] as? Data else { return errSecParam }
                        if s.legacyItems[service]?[account] != nil { return errSecDuplicateItem }
                        s.legacyItems[service, default: [:]][account] = data
                        return errSecSuccess
                    }
                },
                delete: { [self] query in
                    let dict = query as? [String: Any] ?? [:]
                    let isDP = (dict[kSecUseDataProtectionKeychain as String] as? Bool) == true
                    let isSync = (dict[kSecAttrSynchronizable as String] as? Bool) == true
                    let service = dict[kSecAttrService as String] as? String ?? ""
                    let account = dict[kSecAttrAccount as String] as? String
                    return state.withLock { s in
                        if dict[kSecMatchLimit as String] != nil {
                            s.sawMatchLimitOnDelete = true
                        }
                        if isDP || isSync {
                            s.dpCalls += 1
                            return s.dpError
                        }
                        s.legacyDeleteCalls += 1
                        if let account {
                            guard s.legacyItems[service]?.removeValue(forKey: account) != nil else {
                                return errSecItemNotFound
                            }
                            return errSecSuccess
                        }
                        // Real macOS legacy file-based Keychain deletes at most ONE matching item per SecItemDelete call.
                        guard let firstKey = s.legacyItems[service]?.keys.sorted().first else {
                            return errSecItemNotFound
                        }
                        s.legacyItems[service]?.removeValue(forKey: firstKey)
                        return errSecSuccess
                    }
                },
            )
        }
    }

    private static func voidError(_ result: Result<Void, KeychainError>) -> KeychainError? {
        if case let .failure(error) = result { return error }
        return nil
    }

    @Test
    func `SystemKeychainBackend legacy macOS deleteAll deletes every item across services while isolating unrelated services and capping runaway loops`() throws {
        let sim = SimulatedLegacyMacKeychain(dpError: errSecMissingEntitlement)
        let backend = SystemKeychainBackend(ops: sim.makeOps())
        let secrets = SecretStore(backend: backend)

        let unrelatedService = "wiki.qaq.flow.mcp-oauth"
        let unrelatedPayload = Data("{\"oauth\":true}".utf8)
        let unrelatedWrite = backend.write(
            unrelatedPayload,
            service: unrelatedService,
            account: "server-1/tokens",
            synchronizable: false,
            accessible: SecretStore.defaultAccessible,
        )
        #expect(Self.voidError(unrelatedWrite) == nil)

        func populateFourSecrets() throws {
            try secrets.writeModelSecret(ModelSecret(token: "model-tok-1", headers: ["X-A": "1"]), for: "model-1")
            try secrets.writeModelSecret(ModelSecret(token: "model-tok-2", headers: [:]), for: "model-2")
            try secrets.writeMCPHeader("Bearer mcp-hdr-1", for: "mcp-1")
            try secrets.writeMCPHeader("Bearer mcp-hdr-2", for: "mcp-2")
            #expect(sim.count(service: SecretStore.modelSecretService) == 2)
            #expect(sim.count(service: SecretStore.mcpHeaderService) == 2)
        }

        // 1. clearLocalFallbackSecrets removes ALL 4 items (2 models + 2 MCPs) on 1-item-per-call legacy Keychain.
        try populateFourSecrets()
        try secrets.clearLocalFallbackSecrets()
        #expect(sim.count(service: SecretStore.modelSecretService) == 0)
        #expect(sim.count(service: SecretStore.mcpHeaderService) == 0)
        #expect(secrets.readModelSecret(for: "model-1") == nil && secrets.readModelSecret(for: "model-2") == nil)
        #expect(secrets.readMCPHeader(for: "mcp-1") == nil && secrets.readMCPHeader(for: "mcp-2") == nil)
        #expect(sim.storedData(service: unrelatedService, account: "server-1/tokens") == unrelatedPayload)

        // 2. clearAllFlowDownSecrets removes ALL 4 items and ignores sync entitlement unavailable on sync pass.
        try populateFourSecrets()
        try secrets.clearAllFlowDownSecrets()
        #expect(sim.count(service: SecretStore.modelSecretService) == 0)
        #expect(sim.count(service: SecretStore.mcpHeaderService) == 0)
        #expect(secrets.readModelSecret(for: "model-1") == nil && secrets.readModelSecret(for: "model-2") == nil)
        #expect(secrets.readMCPHeader(for: "mcp-1") == nil && secrets.readMCPHeader(for: "mcp-2") == nil)
        #expect(sim.storedData(service: unrelatedService, account: "server-1/tokens") == unrelatedPayload)
        #expect(!sim.sawMatchLimitOnDelete, "kSecMatchLimit must never be passed on SecItemDelete")

        // 3. Safety cap prevents an infinite loop if SecItemDelete anomalously returns errSecSuccess forever.
        let deleteAttempts = OSAllocatedUnfairLock(initialState: 0)
        let runawayOps = SystemKeychainBackend.Ops(
            copyMatching: { _, _ in errSecItemNotFound },
            update: { _, _ in errSecItemNotFound },
            add: { _, _ in errSecSuccess },
            delete: { query in
                let dict = query as? [String: Any] ?? [:]
                if (dict[kSecUseDataProtectionKeychain as String] as? Bool) == true {
                    return errSecMissingEntitlement
                }
                deleteAttempts.withLock { $0 += 1 }
                return errSecSuccess
            },
        )
        let boundedBackend = SystemKeychainBackend(ops: runawayOps, maxLegacyDeletes: 5)
        let cappedResult = boundedBackend.deleteAll(service: SecretStore.modelSecretService, synchronizable: false)
        #expect(Self.voidError(cappedResult) == .osStatus(errSecInternalComponent))
        #expect(deleteAttempts.withLock { $0 } == 5)
    }

    @Test
    func `SystemKeychainBackend falls back from Data Protection to legacy keychain across all entitlement status codes and propagates non-fallback errors`() {
        let fallbackStatuses: [OSStatus] = [
            errSecMissingEntitlement,
            errSecNotAvailable,
            errSecUnimplemented,
            errSecParam,
        ]
        let payload = Data("{\"token\":\"probe\"}".utf8)
        let service = SecretStore.modelSecretService

        for status in fallbackStatuses {
            let sim = SimulatedLegacyMacKeychain(dpError: status)
            let backend = SystemKeychainBackend(ops: sim.makeOps())

            // Synchronizable calls classify all four statuses as .syncEntitlementUnavailable.
            #expect(backend.read(service: service, account: "a1", synchronizable: true) == .failure(.syncEntitlementUnavailable(status)))
            #expect(Self.voidError(backend.write(payload, service: service, account: "a1", synchronizable: true, accessible: SecretStore.defaultAccessible)) == .syncEntitlementUnavailable(status))
            #expect(Self.voidError(backend.delete(service: service, account: "a1", synchronizable: true)) == .syncEntitlementUnavailable(status))
            #expect(Self.voidError(backend.deleteAll(service: service, synchronizable: true)) == .syncEntitlementUnavailable(status))

            // Non-synchronizable calls fall back cleanly to legacy keychain on every entitlement/availability status.
            #expect(Self.voidError(backend.write(payload, service: service, account: "a1", synchronizable: false, accessible: SecretStore.defaultAccessible)) == nil)
            #expect(Self.voidError(backend.write(payload, service: service, account: "a2", synchronizable: false, accessible: SecretStore.defaultAccessible)) == nil)
            #expect(backend.read(service: service, account: "a1", synchronizable: false) == .success(payload))
            #expect(Self.voidError(backend.delete(service: service, account: "a1", synchronizable: false)) == nil)
            #expect(backend.read(service: service, account: "a1", synchronizable: false) == .success(nil))
            #expect(Self.voidError(backend.deleteAll(service: service, synchronizable: false)) == nil)
            #expect(backend.read(service: service, account: "a2", synchronizable: false) == .success(nil))
        }

        // Non-fallback errors (e.g. locked keychain errSecInteractionNotAllowed) must NOT silently fall back.
        let lockedSim = SimulatedLegacyMacKeychain(dpError: errSecInteractionNotAllowed)
        let lockedBackend = SystemKeychainBackend(ops: lockedSim.makeOps())
        #expect(lockedBackend.read(service: service, account: "a1", synchronizable: false) == .failure(.osStatus(errSecInteractionNotAllowed)))
        #expect(Self.voidError(lockedBackend.write(payload, service: service, account: "a1", synchronizable: false, accessible: SecretStore.defaultAccessible)) == .osStatus(errSecInteractionNotAllowed))
        #expect(Self.voidError(lockedBackend.delete(service: service, account: "a1", synchronizable: false)) == .osStatus(errSecInteractionNotAllowed))
        #expect(Self.voidError(lockedBackend.deleteAll(service: service, synchronizable: false)) == .osStatus(errSecInteractionNotAllowed))
        #expect(lockedSim.count(service: service) == 0)
    }

    @Test
    func `a place in the order that is no possible number leaves the template without one`() throws {
        let file = ChatTemplateFile(id: UUID(), name: "T", avatar: Data(), prompt: "p", inheritApplicationPrompt: true, sortIndex: 7)
        let text = try String(decoding: file.encode(), as: UTF8.self)
        let numbers: [(String, Int?)] = [
            ("<integer>7</integer>", 7), ("<real>6.6</real>", 7), ("<real>1e300</real>", nil), ("<real>-1e300</real>", nil), ("<integer>\(Int.max)</integer>", .max),
        ]
        for (written, expected) in numbers {
            let changed = text.replacingOccurrences(of: #"<key>sortIndex</key>\s*<integer>7</integer>"#, with: "<key>sortIndex</key>\(written)", options: .regularExpression)
            #expect(changed.contains("</key>\(written)"))
            #expect(try ChatTemplateFile.decode(from: Data(changed.utf8)).sortIndex == expected, "\(written)")
        }
    }
}
