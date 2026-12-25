@testable import ChatClientKit
import Combine
@preconcurrency @testable import FlowDown
import Foundation
import KWWKAI
import OrderedCollections
import os
import Security
@testable import Storage
import Testing
import UIKit

/// Step 3, commit 5: end-to-end manager wiring (`ModelManager`, `MCPService`, `ChatTemplateManager`) behind
/// `KWWKPathSwitch`, live Keychain reads (zero missing-secret caching), keyless model/MCP handling, refusing
/// unauthenticated sends, foreground refresh, App Group hydration, user export, MCP in-memory runtime status,
/// template drag-reorder & legacy import, foreign-device live refresh under slowed coordination with zero main-thread
/// stalls, and switch-off isolation. Every data-area test ends with `DataAreaSandbox.finish`.
@Suite(.serialized, .globalAppState)
struct SmallFilesManagersTests {
    typealias F = DataAreaFixtures
    typealias Sandbox = DataAreaSandbox

    @MainActor
    private static func withWiredManagers(
        _ label: String,
        body: (DataAreaSandbox, any DataArea, FakeKeychainBackend, SecretStore) async throws -> Void,
    ) async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        await DataAreaMigrationCoordinator.shared.resetForTesting()
        let sandbox = try DataAreaSandbox(label)
        defer { sandbox.finish() }

        let result = try sandbox.setup(sandbox.environment(iCloud: false, syncEnabled: false))
        let area = result.area
        let backend = FakeKeychainBackend()
        let secretStore = SecretStore(backend: backend)

        let origRootSource = FDConvSession.packageRootSource
        let origModelSecrets = ModelManager.shared.secretStore
        let origMCPSecrets = MCPService.shared.secretStore
        let origForbids = DataAreaQueue.forbidsMainThreadWaits
        let origDelay = DataAreaFiles.coordinationDelay
        let origThreadProbe = DataAreaFiles.threadProbe
        let origPresenterHook = DataAreaFilePresenterRegistry.onRegistration

        let emptyLegacyReader = LegacySQLiteReader(databaseDir: sandbox.folder.appendingPathComponent("NoLegacyDB", isDirectory: true))
        let previousEnv = AppEnvironment.swapForTesting(.init(legacyDatabase: emptyLegacyReader))

        FDConvSession.packageRootSource = .init(resolve: { area.conversationsURL }, state: { .ready(area.conversationsURL) })
        await SmallFilesCoordinator.shared.activate(area: area, secretStore: secretStore)

        @MainActor
        func cleanUp() async {
            DataAreaFiles.coordinationDelay = origDelay
            DataAreaFiles.threadProbe = origThreadProbe
            DataAreaQueue.forbidsMainThreadWaits = origForbids
            DataAreaFilePresenterRegistry.onRegistration = origPresenterHook
            await SmallFilesCoordinator.shared.deactivate()
            AppEnvironment.restoreForTesting(previousEnv)
            emptyLegacyReader.close()
            ModelManager.shared.secretStore = origModelSecrets
            MCPService.shared.secretStore = origMCPSecrets
            FDConvSession.packageRootSource = origRootSource
            ModelManager.shared.cloudModels.send(ModelManager.shared.scanCloudModels())
            MCPService.shared.updateFromDatabase()
            ChatTemplateManager.shared.reloadFromStorage()
        }

        do {
            try await body(sandbox, area, backend, secretStore)
        } catch {
            await cleanUp()
            throw error
        }

        await cleanUp()
    }

    // MARK: 1. All 3 Managers CRUD, Zero Legacy DB Writes, Pre-6.0 Overlay, Export/AppGroup Hydration, MCP Runtime Isolation, Template Reorder

    @Test @MainActor
    func `managers write only to small files and Keychain, keep DB overlay, hydrate exports and App Group, keep MCP runtime in memory, and persist template order`() async throws {
        try await Self.withWiredManagers("managers-crud") { sandbox, area, _, secretStore in
            // Seed pre-6.0 DB rows (simulating unmigrated 5.x data) into a read-only LegacySQLiteReader.
            let legacyDir = sandbox.folder.appendingPathComponent("LegacyOverlayDB", isDirectory: true)
            try FileManager.default.createDirectory(at: legacyDir, withIntermediateDirectories: true)
            let legacyModel = CloudModel(
                deviceId: "legacy-dev", objectId: "legacy-model-id", model_identifier: "legacy/model",
                endpoint: "https://legacy.invalid/v1/chat/completions", token: "legacy-db-tok",
            )
            let legacyMCP = ModelContextServer(name: "Legacy MCP", endpoint: "https://legacy-mcp.invalid/mcp", header: "Bearer legacy")
            legacyMCP.objectId = "legacy-mcp-id"
            let legacyTemplateId = UUID()
            do {
                let seeder = try SQLiteTestSeeder(databaseDir: legacyDir)
                try seeder.insert(legacyModel)
                try seeder.insert(legacyMCP)
                try seeder.insert(ChatTemplateRecord(
                    deviceId: "legacy-dev", objectId: legacyTemplateId.uuidString, name: "Legacy Template",
                    avatar: Data([1, 2]), prompt: "Legacy prompt", inheritApplicationPrompt: true, sortIndex: 0,
                ))
                try seeder.checkpointAndClose()
            }
            let legacyReader = LegacySQLiteReader(databaseDir: legacyDir)
            let previousOverlay = AppEnvironment.swapForTesting(.init(legacyDatabase: legacyReader))
            defer {
                AppEnvironment.restoreForTesting(previousOverlay)
                legacyReader.close()
            }
            await SmallFilesCoordinator.shared.reloadNow()
            #expect(ModelManager.shared.cloudModel(identifier: legacyModel.id)?.token == "legacy-db-tok", "pre-6.0 DB overlay visible")
            #expect(MCPService.shared.server(with: legacyMCP.id)?.name == "Legacy MCP")
            #expect(ChatTemplateManager.shared.template(for: legacyTemplateId)?.name == "Legacy Template")

            // --- CloudModel CRUD (zero writes to legacy DB!) ---
            let createdModel = CloudModel(
                deviceId: Storage.deviceId,
                model_identifier: "provider/fast-1",
                endpoint: "https://provider.invalid/v1/chat/completions",
                token: "model-secret-bearer-01",
                headers: ["X-Org": "org-secret-01"],
                bodyFields: #"{"temperature":0.4}"#,
                context: .long_100k,
                capabilities: [.tool, .visual],
                comment: "Fast model",
                name: "Fast 1",
                response_format: .chatCompletions,
            )
            ModelManager.shared.insertCloudModel(createdModel)
            await ModelManager.shared.waitForPendingCloudModelWrites()

            #expect(legacyDB.cloudModel(with: createdModel.id) == nil, "new cloud model must NEVER be written to legacy DB")
            let rawModelData = try DataAreaFiles.read(SmallFileKind.model.fileURL(in: area, id: createdModel.id))
            let rawModelText = String(decoding: rawModelData, as: UTF8.self)
            #expect(!rawModelText.contains("model-secret-bearer-01") && !rawModelText.contains("org-secret-01"))
            #expect(rawModelText.contains("temperature"))
            #expect(secretStore.readModelSecret(for: createdModel.id) == ModelSecret(
                token: "model-secret-bearer-01",
                headers: ["X-Org": "org-secret-01"],
                boundEndpointOrigin: "https://provider.invalid",
                boundModelListOrigin: "https://provider.invalid",
            ))

            // Explicit user export includes hydrated token + headers.
            let exportedModelData = try ModelManager.shared.exportCloudModelData(identifier: createdModel.id)
            let decodedExport = try PropertyListDecoder().decode(CloudModel.self, from: exportedModelData)
            #expect(decodedExport.token == "model-secret-bearer-01" && decodedExport.headers == ["X-Org": "org-secret-01"])

            // Local App Group translation-extension copy is hydrated with token + headers.
            let appGroupDir = sandbox.folder.appendingPathComponent("AppGroupCloudModels", isDirectory: true)
            ModelManager.shared.dumpEligibleModelsToAppGroup(into: appGroupDir)
            let appGroupPlist = appGroupDir.appendingPathComponent(createdModel.id).appendingPathExtension("plist")
            let decodedAppGroup = try PropertyListDecoder().decode(CloudModel.self, from: Data(contentsOf: appGroupPlist))
            #expect(decodedAppGroup.token == "model-secret-bearer-01" && decodedAppGroup.headers == ["X-Org": "org-secret-01"])

            // Duplicating cloud model via ModelActions.duplicateCloud creates an independent copy without mutating original.
            let duplicated = try #require(ModelActions.duplicateCloud(identifier: createdModel.id, insertCopy: true))
            await ModelManager.shared.waitForPendingCloudModelWrites()
            #expect(duplicated.id != createdModel.id)
            #expect(ModelManager.shared.cloudModel(identifier: createdModel.id)?.model_identifier == "provider/fast-1")
            #expect(ModelManager.shared.cloudModel(identifier: duplicated.id)?.token == "model-secret-bearer-01")
            #expect(legacyDB.cloudModel(with: duplicated.id) == nil)
            ModelManager.shared.removeCloudModel(identifier: duplicated.id)
            await ModelManager.shared.waitForPendingCloudModelWrites()
            #expect(secretStore.readModelSecret(for: duplicated.id) == nil)

            // File overrides pre-6.0 DB row by objectId, and deletion marker hides DB row.
            ModelManager.shared.editCloudModel(identifier: legacyModel.id) { $0.update(\.name, to: "Overridden From File") }
            await ModelManager.shared.waitForPendingCloudModelWrites()
            #expect(ModelManager.shared.cloudModel(identifier: legacyModel.id)?.name == "Overridden From File")
            #expect(legacyDB.cloudModel(with: legacyModel.id)?.name == "", "DB row remained untouched")
            ModelManager.shared.removeCloudModel(identifier: legacyModel.id)
            await ModelManager.shared.waitForPendingCloudModelWrites()
            #expect(ModelManager.shared.cloudModel(identifier: legacyModel.id) == nil, "deletion marker hides pre-6.0 DB row")

            // --- MCPService CRUD + runtime status strictly in memory + local enabledStore/OAuth untouched ---
            let origMCPFactory = MCPService.shared.connectionFactory
            let origOAuth = MCPService.shared.oauth
            let oauthMemStore = MCPOAuthMemoryStore()
            let oauthMgr = MCPOAuthManager(store: oauthMemStore, presenter: MCPOAuthWebPresenter())
            MCPService.shared.oauth = oauthMgr
            defer {
                MCPService.shared.connectionFactory = origMCPFactory
                MCPService.shared.oauth = origOAuth
            }

            let createdMCP = MCPService.shared.create {
                $0.update(\.name, to: "Files MCP")
                $0.update(\.endpoint, to: "https://files-mcp.invalid/mcp")
                $0.update(\.header, to: #"{"Authorization":"Bearer mcp-hdr-secret-99"}"#)
                $0.update(\.isEnabled, to: false)
            }
            await MCPService.shared.waitForPendingMCPWrites()
            #expect(legacyDB.modelContextServerWith(createdMCP.id) == nil, "new MCP server must NEVER be written to legacy DB")
            let mcpFileURL = SmallFileKind.mcp.fileURL(in: area, id: createdMCP.id)
            let mcpBytesBeforeConnect = try DataAreaFiles.read(mcpFileURL)
            let mcpAttrBefore = try FileManager.default.attributesOfItem(atPath: mcpFileURL.path)
            #expect(!String(decoding: mcpBytesBeforeConnect, as: UTF8.self).contains("mcp-hdr-secret-99"))
            #expect(secretStore.readMCPHeader(for: createdMCP.id) == #"{"Authorization":"Bearer mcp-hdr-secret-99"}"#)

            // Runtime status updates (`skipSync: true`, connecting/disconnecting) must NEVER mutate `.fdmcp` on disk!
            let spy = MCPTestSpy(toolNames: ["search"])
            MCPService.shared.connectionFactory = { _ in spy }
            let testResult: Result<String, Swift.Error> = await withCheckedContinuation { cont in
                MCPService.shared.testConnection(serverID: createdMCP.id) { cont.resume(returning: $0) }
            }
            #expect((try? testResult.get()) == "Files MCP: search")
            MCPService.shared.edit(identifier: createdMCP.id, skipSync: true) {
                $0.update(\.connectionStatus, to: .connected)
                $0.update(\.lastConnected, to: Date())
            }
            await MCPService.shared.waitForPendingMCPWrites()
            #expect(MCPService.shared.server(with: createdMCP.id)?.connectionStatus == .connected)
            #expect(try DataAreaFiles.read(mcpFileURL) == mcpBytesBeforeConnect, "connecting/status update must NOT mutate .fdmcp")
            let mcpAttrAfter = try FileManager.default.attributesOfItem(atPath: mcpFileURL.path)
            #expect((mcpAttrBefore[.modificationDate] as? Date) == (mcpAttrAfter[.modificationDate] as? Date))

            // User export `.fdmcp` includes hydrated header!
            let exportedMCPData = try MCPService.shared.exportServerData(try #require(MCPService.shared.server(with: createdMCP.id)))
            let decodedExportMCP = try ModelContextServer.decodeCompatible(from: exportedMCPData)
            #expect(decodedExportMCP.header == #"{"Authorization":"Bearer mcp-hdr-secret-99"}"#)

            // Local per-device enabled toggle stays in UserDefaults; deleting wipes marker, file, Keychain.
            MCPService.shared.setEnabled(true, for: createdMCP.id)
            #expect(MCPService.shared.isEnabled(for: createdMCP.id))
            MCPService.shared.remove(createdMCP.id)
            await MCPService.shared.waitForPendingMCPWrites()
            #expect(MCPService.shared.server(with: createdMCP.id) == nil && secretStore.readMCPHeader(for: createdMCP.id) == nil)
            #expect(F.exists(SmallFileKind.mcp.markerURL(in: area, id: createdMCP.id)))

            // --- ChatTemplateManager CRUD, reorder persistence, and legacy .fdtemplate import ---
            let t1 = ChatTemplate(id: UUID(), name: "First", avatar: Data([1]), prompt: "Prompt 1", inheritApplicationPrompt: true)
            let t2 = ChatTemplate(id: UUID(), name: "Second", avatar: Data([2]), prompt: "Prompt 2", inheritApplicationPrompt: false)
            ChatTemplateManager.shared.addTemplate(t1)
            ChatTemplateManager.shared.addTemplate(t2)
            await ChatTemplateManager.shared.waitForPendingTemplateWrites()
            #expect(legacyDB.template(with: t1.id.uuidString) == nil && legacyDB.template(with: t2.id.uuidString) == nil, "templates never write to legacy DB")

            // Drag reorder reverses order and persists sortIndex to .fdtemplate files.
            ChatTemplateManager.shared.reorderTemplates([t2.id, t1.id, legacyTemplateId])
            await ChatTemplateManager.shared.waitForPendingTemplateWrites()
            #expect(Array(ChatTemplateManager.shared.templates.keys) == [t2.id, t1.id, legacyTemplateId])
            await SmallFilesCoordinator.shared.reloadNow(kinds: [.template])
            #expect(Array(ChatTemplateManager.shared.templates.keys) == [t2.id, t1.id, legacyTemplateId], "reordered order persists across reload")

            // Legacy 5-field .fdtemplate imports cleanly and appends to end!
            struct LegacyTemplate: Encodable {
                var id: UUID
                var name: String
                var avatar: Data
                var prompt: String
                var inheritApplicationPrompt: Bool
            }
            let plistEnc = PropertyListEncoder()
            plistEnc.outputFormat = .xml
            let legacyPlist = try plistEnc.encode(LegacyTemplate(
                id: UUID(), name: "Imported Legacy", avatar: Data([9]), prompt: "Imported prompt", inheritApplicationPrompt: true,
            ))
            let importedTemplate = try ChatTemplateManager.shared.importTemplate(from: legacyPlist)
            await ChatTemplateManager.shared.waitForPendingTemplateWrites()
            #expect(Array(ChatTemplateManager.shared.templates.keys).last == importedTemplate.id)
            #expect(legacyDB.template(with: importedTemplate.id.uuidString) == nil)
        }
    }

    // MARK: 2. Live Keychain Reads, No Caching Missing Secret, Keyless Models/MCP, Foreground Recovery, Refuse Send

    @Test @MainActor
    func `foreign model and MCP with missing Keychain secret refuse requests until secret arrives, while keyless models send normally`() async throws {
        try await Self.withWiredManagers("managers-keychain-live") { _, area, backend, secretStore in
            let ts = Date(timeIntervalSince1970: 1_735_100_000)

            // 1. Foreign `.fdmodel` with `hasSecret == true` and EMPTY Keychain.
            let foreignModelId = UUID().uuidString
            let foreignModelFile = CloudModelFile(
                objectId: foreignModelId, deviceId: "other-mac", model_identifier: "remote/chat-1",
                model_list_endpoint: "", creation: ts, modified: ts,
                endpoint: "https://remote.invalid/v1/chat/completions",
                bodyFields: "", capabilities: [.tool], context: .medium_64k,
                name: "Synced Remote Model", modifiedMs: 1_735_100_000_000, hasSecret: true,
            )
            try SmallFileStore.save(foreignModelFile, in: area)

            // 2. Keyless models (`hasSecret == false`): both empty-headers and default-headers local Ollama gateway!
            let ollamaModel = CloudModel(
                deviceId: Storage.deviceId, model_identifier: "llama3.2",
                endpoint: "http://127.0.0.1:11434/v1/chat/completions",
                token: "", // default headers = CloudModel.defaultHeaders!
                name: "Local Ollama",
            )
            let emptyHeaderKeyless = CloudModel(
                deviceId: Storage.deviceId, model_identifier: "local-gw",
                endpoint: "http://127.0.0.1:8080/v1/chat/completions",
                token: "", headers: [:], name: "Keyless Gateway",
            )
            ModelManager.shared.insertCloudModel(ollamaModel)
            ModelManager.shared.insertCloudModel(emptyHeaderKeyless)
            await ModelManager.shared.waitForPendingCloudModelWrites()

            // 3. Foreign `.fdmcp` with `hasSecret == true` (missing header) and keyless `.fdmcp` (`hasSecret == false`).
            let foreignMCPId = UUID().uuidString
            try SmallFileStore.save(MCPServerFile(
                objectId: foreignMCPId, deviceId: "other-mac", name: "Secret MCP",
                endpoint: "https://secret-mcp.invalid/mcp", creation: ts, modified: ts,
                modifiedMs: 1_735_100_000_000, hasSecret: true,
            ), in: area)
            let keylessMCPId = UUID().uuidString
            try SmallFileStore.save(MCPServerFile(
                objectId: keylessMCPId, deviceId: "other-mac", name: "Public MCP",
                endpoint: "https://public-mcp.invalid/mcp", creation: ts, modified: ts,
                modifiedMs: 1_735_100_000_000, hasSecret: false,
            ), in: area)

            await SmallFilesCoordinator.shared.reloadNow()

            // Keyless models NEVER report missing key!
            #expect(!ModelManager.shared.isMissingSecret(forCloudModel: ollamaModel.id))
            #expect(!ModelManager.shared.isMissingSecret(forCloudModel: emptyHeaderKeyless.id))
            #expect(ModelManager.shared.missingSecretMessage(forCloudModel: ollamaModel.id) == nil)
            #expect(throws: Never.self) { try ModelManager.shared.ensureCloudModelSecretAvailable(for: ollamaModel.id) }
            #expect(throws: Never.self) { try ModelManager.shared.ensureCloudModelSecretAvailable(for: emptyHeaderKeyless.id) }

            // Foreign model with hasSecret == true and empty Keychain reports missing key (no middle dot) & refuses send!
            #expect(ModelManager.shared.isMissingSecret(forCloudModel: foreignModelId))
            let missingMsg = try #require(ModelManager.shared.missingSecretMessage(forCloudModel: foreignModelId))
            #expect(!missingMsg.contains(" · "))

            let editor = CloudModelEditorController(identifier: foreignModelId)
            editor.loadViewIfNeeded()
            #expect(editor.tokenInfoView?.value == missingMsg, "model detail shows missing API key notice")

            // ModelManager.infer refuses sending before any HTTP request is made.
            await #expect(throws: CloudModelSecretError.self) {
                _ = try await ModelManager.shared.infer(with: foreignModelId, input: [.user(content: .text("hi"))])
            }
            // KWWKModelRegistry refuses sending with 0 HTTP requests!
            let httpClient = KWWKCapturingHTTPClient()
            let foreignModelSnapshot = try #require(ModelManager.shared.cloudModel(identifier: foreignModelId))
            let blockedRegistry = await KWWKModelRegistry.registry(cloudModels: [foreignModelSnapshot], tools: nil, client: httpClient, manager: .shared)
            let kwwkModel = try #require(KWWKModelRegistry.model(for: foreignModelId))
            let blockedStream = try await KWWKAI.stream(
                model: kwwkModel,
                context: KWWKAI.Context(messages: [.user(KWWKAI.UserMessage(text: "hi"))]),
                options: nil,
                registry: blockedRegistry,
            )
            for await _ in blockedStream {}
            let blockedResult = await blockedStream.result()
            #expect(blockedResult.stopReason == .error && httpClient.requests.isEmpty, "refused sending with empty credentials")

            // Foreign MCP with missing header refuses testConnection; keyless MCP connects normally!
            let origMCPFactory = MCPService.shared.connectionFactory
            defer { MCPService.shared.connectionFactory = origMCPFactory }
            let secretMCPSpy = MCPTestSpy(toolNames: ["secret-tool"])
            let publicMCPSpy = MCPTestSpy(toolNames: ["public-tool"])
            MCPService.shared.connectionFactory = { server in
                server.id == foreignMCPId ? secretMCPSpy : publicMCPSpy
            }
            #expect(MCPService.shared.isMissingSecret(forServer: foreignMCPId))
            #expect(!MCPService.shared.isMissingSecret(forServer: keylessMCPId))
            let blockedMCPResult: Result<String, Swift.Error> = await withCheckedContinuation { cont in
                MCPService.shared.testConnection(serverID: foreignMCPId) { cont.resume(returning: $0) }
            }
            if case let .failure(err) = blockedMCPResult {
                #expect(err is FlowDown.MCPError)
            } else {
                Issue.record("expected missing-secret failure for MCP server")
            }
            #expect(secretMCPSpy.connectCount == 0, "refused connecting unauthenticated MCP")

            let publicMCPResult: Result<String, Swift.Error> = await withCheckedContinuation { cont in
                MCPService.shared.testConnection(serverID: keylessMCPId) { cont.resume(returning: $0) }
            }
            #expect((try? publicMCPResult.get()) == "Public MCP: public-tool" && publicMCPSpy.connectCount == 1)

            // --- Now iCloud Keychain delivers the secrets (with ZERO user action!) ---
            try secretStore.writeModelSecret(ModelSecret(token: "arrived-late-token", headers: ["X-Late": "yes"]), for: foreignModelId)
            try secretStore.writeMCPHeader(#"{"Authorization":"Bearer arrived-late-mcp"}"#, for: foreignMCPId)

            // Live read succeeds IMMEDIATELY without caching the previous nil!
            #expect(!ModelManager.shared.isMissingSecret(forCloudModel: foreignModelId))
            #expect(ModelManager.shared.cloudModel(identifier: foreignModelId)?.token == "arrived-late-token")
            #expect(!MCPService.shared.isMissingSecret(forServer: foreignMCPId))

            // Foreground notification automatically clears the editor notice!
            SmallFilesCoordinator.shared.handleForeground()
            try await ConvTest.waitUntil(timeout: .seconds(5)) {
                editor.tokenInfoView?.value == String(localized: "Configured")
            }

            // Sending now succeeds with the hydrated token and headers!
            let hydratedSnapshot = try #require(ModelManager.shared.cloudModel(identifier: foreignModelId))
            let workingRegistry = await KWWKModelRegistry.registry(cloudModels: [hydratedSnapshot], tools: nil, client: httpClient, manager: .shared)
            let okStream = try await KWWKAI.stream(
                model: kwwkModel,
                context: KWWKAI.Context(messages: [.user(KWWKAI.UserMessage(text: "hi"))]),
                options: nil,
                registry: workingRegistry,
            )
            for await _ in okStream {}
            let okResult = await okStream.result()
            #expect(okResult.stopReason != .error && httpClient.requests.count == 1)
            #expect(httpClient.requests.last?.headers["X-Late"] == "yes")

            // MCP connection now succeeds too!
            let okMCPResult: Result<String, Swift.Error> = await withCheckedContinuation { cont in
                MCPService.shared.testConnection(serverID: foreignMCPId) { cont.resume(returning: $0) }
            }
            #expect((try? okMCPResult.get()) == "Secret MCP: secret-tool" && secretMCPSpy.connectCount == 1)

            // Keyless model sends cleanly through KWWKModelRegistry too!
            let keylessSnapshot = try #require(ModelManager.shared.cloudModel(identifier: ollamaModel.id))
            let keylessRegistry = await KWWKModelRegistry.registry(cloudModels: [keylessSnapshot], tools: nil, client: httpClient, manager: .shared)
            let keylessKWWK = try #require(KWWKModelRegistry.model(for: ollamaModel.id))
            let keylessStream = try await KWWKAI.stream(
                model: keylessKWWK,
                context: KWWKAI.Context(messages: [.user(KWWKAI.UserMessage(text: "hello ollama"))]),
                options: nil,
                registry: keylessRegistry,
            )
            for await _ in keylessStream {}
            let keylessResult = await keylessStream.result()
            #expect(keylessResult.stopReason != .error && httpClient.requests.count == 2)

            // Keychain write failure tracks in Local/secret-failures.json (never in data area) and clears on success!
            backend.forcedWriteError = errSecIO
            let failModel = CloudModel(deviceId: Storage.deviceId, model_identifier: "kc-fail", endpoint: "https://fail.invalid", token: "cannot-save")
            ModelManager.shared.insertCloudModel(failModel)
            await ModelManager.shared.waitForPendingCloudModelWrites()
            #expect(ModelManager.shared.cloudModelSecretStatus(for: failModel.id) == .saveFailed)
            #expect(ModelManager.shared.missingSecretMessage(forCloudModel: failModel.id) == String(localized: "Please re-enter the authorization token."))

            backend.forcedWriteError = nil
            ModelManager.shared.editCloudModel(identifier: failModel.id) { $0.update(\.token, to: "saved-now") }
            await ModelManager.shared.waitForPendingCloudModelWrites()
            #expect(ModelManager.shared.cloudModelSecretStatus(for: failModel.id) == .available)
        }
    }

    // MARK: 3. Slowed Data Area Main-Thread Responsiveness & Foreign Device Live Refresh Without Relaunch

    @Test @MainActor
    func `slowed data area never blocks main thread on small-file CRUD and foreign device changes refresh live without relaunch`() async throws {
        try await Self.withWiredManagers("managers-slow-foreign") { _, area, _, _ in
            let threadProbe = DataAreaNotes<Bool>()
            let presenterRegs = DataAreaNotes<(isAdd: Bool, isMain: Bool)>()
            DataAreaQueue.forbidsMainThreadWaits = true
            DataAreaFiles.coordinationDelay = 0.25
            DataAreaFiles.threadProbe = { threadProbe.add($0) }
            DataAreaFilePresenterRegistry.onRegistration = { isAdd, isMain in
                presenterRegs.add((isAdd, isMain))
            }

            // Re-activate so scanner presenter registration is captured under onRegistration hook.
            await SmallFilesCoordinator.shared.activate(area: area, secretStore: ModelManager.shared.secretStore)
            await DataAreaFilePresenterRegistry.waitForPendingOperationsAsync()

            // Main-thread CRUD must return well under coordinationDelay (0.25s).
            let start = DispatchTime.now().uptimeNanoseconds
            let localModel = CloudModel(deviceId: Storage.deviceId, model_identifier: "fast-ui-model", endpoint: "https://fast.invalid", token: "tok-ui")
            ModelManager.shared.insertCloudModel(localModel)
            let localMCP = MCPService.shared.create {
                $0.update(\.name, to: "Fast UI MCP")
                $0.update(\.endpoint, to: "https://fast-mcp.invalid/mcp")
                $0.update(\.isEnabled, to: false)
            }
            let localTemplate = ChatTemplate(id: UUID(), name: "Fast UI Template", avatar: Data([1]), prompt: "Fast", inheritApplicationPrompt: true)
            ChatTemplateManager.shared.addTemplate(localTemplate)
            let elapsed = TimeInterval(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000_000
            #expect(elapsed < 0.20, "small-file CRUD blocked main thread for \(elapsed)s")
            await SmallFilesCoordinator.shared.waitForPendingWrites()

            // Foreign device writes new model, MCP server, and template directly to disk -> live refresh without relaunch!
            let ts = Date(timeIntervalSince1970: 1_735_200_000)
            let foreignModelId = UUID().uuidString
            let foreignMCPId = UUID().uuidString
            let foreignTemplateId = UUID()
            let foreignModel = CloudModelFile(
                objectId: foreignModelId, deviceId: "foreign-ipad", model_identifier: "foreign/live-model",
                model_list_endpoint: "", creation: ts, modified: ts, endpoint: "https://foreign.invalid",
                name: "Foreign Model", modifiedMs: 1_735_200_000_000, hasSecret: false,
            )
            let foreignMCP = MCPServerFile(
                objectId: foreignMCPId, deviceId: "foreign-ipad", name: "Foreign MCP",
                endpoint: "https://foreign-mcp.invalid/mcp", creation: ts, modified: ts,
                modifiedMs: 1_735_200_000_000, hasSecret: false,
            )
            let foreignTemplate = ChatTemplateFile(
                id: foreignTemplateId, name: "Foreign Template", avatar: Data([7]), prompt: "Synced prompt",
                inheritApplicationPrompt: true, deviceId: "foreign-ipad", sortIndex: 5,
                creation: ts, modified: ts, modifiedMs: 1_735_200_000_000,
            )

            try await ConvTest.runOffMain {
                try SmallFileStore.save(foreignModel, in: area)
                try SmallFileStore.save(foreignMCP, in: area)
                try SmallFileStore.save(foreignTemplate, in: area)
            }

            try await ConvTest.waitUntil(timeout: .seconds(15)) {
                ModelManager.shared.cloudModel(identifier: foreignModelId)?.name == "Foreign Model"
                    && MCPService.shared.server(with: foreignMCPId)?.name == "Foreign MCP"
                    && ChatTemplateManager.shared.template(for: foreignTemplateId)?.name == "Foreign Template"
            }

            // Foreign device updates model name and deletes foreign MCP + template -> live refresh without relaunch!
            var updatedForeignModel = foreignModel
            updatedForeignModel.name = "Foreign Model Updated"
            updatedForeignModel.modifiedMs = 1_735_200_005_000
            let updatedModelToSave = updatedForeignModel
            try await ConvTest.runOffMain {
                try SmallFileStore.save(updatedModelToSave, in: area)
                try SmallFileStore.delete(id: foreignMCPId, kind: .mcp, in: area)
                try SmallFileStore.delete(id: foreignTemplateId.uuidString, kind: .template, in: area)
            }

            try await ConvTest.waitUntil(timeout: .seconds(15)) {
                ModelManager.shared.cloudModel(identifier: foreignModelId)?.name == "Foreign Model Updated"
                    && MCPService.shared.server(with: foreignMCPId) == nil
                    && ChatTemplateManager.shared.template(for: foreignTemplateId) == nil
            }

            // Cleanup local items and verify zero coordinated accesses or presenter registrations ran on main!
            ModelManager.shared.removeCloudModel(identifier: localModel.id)
            MCPService.shared.remove(localMCP.id)
            ChatTemplateManager.shared.remove(for: localTemplate.id)
            await SmallFilesCoordinator.shared.waitForPendingWrites()
            await SmallFilesCoordinator.shared.deactivate()
            await DataAreaFilePresenterRegistry.waitForPendingOperationsAsync()

            #expect(!threadProbe.all.isEmpty && !threadProbe.all.contains(true), "no coordinated access ran on main thread")
            let regs = presenterRegs.all
            #expect(regs.contains { $0.isAdd } && regs.contains { !$0.isAdd })
            #expect(!regs.contains { $0.isMain }, "small-file NSFilePresenter add/remove never ran on main thread")
        }
    }

    // MARK: A Reload And A Save At The Same Time

    @Test @MainActor
    func `what is saved after a reload read the files and before it is adopted stays as it was saved`() async throws {
        try await Self.withWiredManagers("managers-reload-race") { _, area, _, _ in
            /// Reads the files, runs `save`, and lets the save reach the disk, all before the main thread adopts what was read.
            func reloadOvertakenBy(_ save: () -> Void) async {
                DataAreaQueue.smallFiles(.model).enqueue {
                    let read = SmallFileStore.loadAll(CloudModelFile.self, in: area)
                    DispatchQueue.main.async { ModelManager.shared.adoptDataAreaLoad(read, for: area) }
                }
                DataAreaQueue.smallFiles(.mcp).enqueue {
                    let read = SmallFileStore.loadAll(MCPServerFile.self, in: area)
                    DispatchQueue.main.async { MCPService.shared.adoptDataAreaLoad(read, for: area) }
                }
                DataAreaQueue.smallFiles(.template).enqueue {
                    let read = SmallFileStore.loadAll(ChatTemplateFile.self, in: area)
                    DispatchQueue.main.async { ChatTemplateManager.shared.adoptDataAreaLoad(read, for: area) }
                }
                save()
                holdMainUntilSaved()
                await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
            }
            func holdMainUntilSaved() {
                let saved = DispatchSemaphore(value: 0)
                for kind in SmallFileKind.allCases { DataAreaQueue.smallFiles(kind).enqueue { saved.signal() } }
                for _ in SmallFileKind.allCases { #expect(saved.wait(timeout: .now() + 20) == .success) }
            }

            let originalDefault = ModelManager.ModelIdentifier.defaultModelForConversation
            defer { ModelManager.ModelIdentifier.defaultModelForConversation = originalDefault }
            let model = CloudModel(
                deviceId: Storage.deviceId, objectId: "race-model", model_identifier: "race/model",
                endpoint: "https://race.invalid/v1/chat/completions", token: "", name: "Added",
            )
            let server = ModelContextServer(name: "Added", endpoint: "https://race.invalid/mcp", header: "")
            server.objectId = "race-mcp"
            let template = ChatTemplate(id: UUID(), name: "Added", avatar: Data([1]), prompt: "", inheritApplicationPrompt: true)
            func names() -> [String?] {
                [
                    ModelManager.shared.cloudModel(identifier: model.id)?.name,
                    MCPService.shared.server(with: server.id)?.name,
                    ChatTemplateManager.shared.template(for: template.id)?.name,
                ]
            }

            await reloadOvertakenBy {
                ModelManager.shared.insertCloudModel(model)
                ModelManager.ModelIdentifier.defaultModelForConversation = model.id
                MCPService.shared.insert(server)
                ChatTemplateManager.shared.addTemplate(template)
            }
            #expect(names() == ["Added", "Added", "Added"])
            #expect(ModelManager.ModelIdentifier.defaultModelForConversation == model.id)

            await reloadOvertakenBy {
                ModelManager.shared.editCloudModel(identifier: model.id) { $0.update(\.name, to: "Edited") }
                MCPService.shared.edit(identifier: server.id) { $0.update(\.name, to: "Edited") }
                var edited = template
                edited.name = "Edited"
                ChatTemplateManager.shared.update(edited)
            }
            #expect(names() == ["Edited", "Edited", "Edited"])
            #expect(ModelManager.ModelIdentifier.defaultModelForConversation == model.id)

            // What another device saves after that is read as usual.
            try await ConvTest.runOffMain {
                let later = Int64(Date().timeIntervalSince1970 * 1000) + 60000
                var model = try #require(SmallFileStore.loadAll(CloudModelFile.self, in: area).items.first { $0.objectId == "race-model" })
                model.name = "Elsewhere"
                model.modifiedMs = later
                try SmallFileStore.save(model, in: area)
                var server = try #require(SmallFileStore.loadAll(MCPServerFile.self, in: area).items.first { $0.objectId == "race-mcp" })
                server.name = "Elsewhere"
                server.modifiedMs = later
                try SmallFileStore.save(server, in: area)
                var template = try #require(SmallFileStore.loadAll(ChatTemplateFile.self, in: area).items.first { $0.name == "Edited" })
                template.name = "Elsewhere"
                template.modifiedMs = later
                try SmallFileStore.save(template, in: area)
            }
            await SmallFilesCoordinator.shared.reloadNow()
            #expect(names() == ["Elsewhere", "Elsewhere", "Elsewhere"])
        }
    }

    @Test @MainActor
    func `files that say the largest numbers there are can still be changed`() async throws {
        try await SyncedDevice.with("largest-numbers") { device in
            let area = try await device.open()
            let first = ChatTemplate(name: "First", avatar: Data(), prompt: "p", inheritApplicationPrompt: true)
            try await ConvTest.runOffMain {
                try SmallFileStore.save(ChatTemplateFile(
                    id: first.id, name: "First", avatar: Data(), prompt: "p", inheritApplicationPrompt: true, sortIndex: .max, creation: .now, modified: .now, modifiedMs: .max,
                ), in: area)
                try SmallFileStore.save(CloudModelFile(
                    objectId: "largest", deviceId: "d", model_identifier: "m", model_list_endpoint: "", creation: .now, modified: .now,
                    endpoint: "https://largest.example.invalid/v1/chat/completions", name: "First", modifiedMs: .max,
                ), in: area)
                try SmallFileStore.save(MCPServerFile(objectId: "largest-mcp", deviceId: "d", name: "First", endpoint: "https://largest.example.invalid/mcp", modifiedMs: .max), in: area)
            }
            await SmallFilesCoordinator.shared.reloadNow()
            var changed = try #require(ChatTemplateManager.shared.template(for: first.id))
            changed.name = "Changed"
            ChatTemplateManager.shared.update(changed)
            let second = ChatTemplate(name: "Second", avatar: Data(), prompt: "p", inheritApplicationPrompt: true)
            ChatTemplateManager.shared.addTemplate(second)
            let model = try #require(ModelManager.shared.cloudModels.value.first { $0.objectId == "largest" })
            ModelManager.shared.editCloudModel(identifier: model.id) { $0.update(\.name, to: "Changed") }
            let server = try #require(MCPService.shared.servers.value.first { $0.objectId == "largest-mcp" })
            MCPService.shared.edit(identifier: server.id) { $0.update(\.name, to: "Changed") }
            await SmallFilesCoordinator.shared.waitForPendingWrites()
            await device.settle()
            await SmallFilesCoordinator.shared.reloadNow()

            #expect(ChatTemplateManager.shared.template(for: first.id)?.name == "Changed")
            #expect(ChatTemplateManager.shared.template(for: second.id) != nil)
            #expect(ModelManager.shared.cloudModel(identifier: model.id)?.name == "Changed")
            #expect(MCPService.shared.server(with: server.id)?.name == "Changed")
        }
    }
}
