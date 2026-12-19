import Combine
@preconcurrency @testable import FlowDown
import Foundation
import OrderedCollections
import os
import Security
@testable import Storage
import Testing
import UIKit

/// Step 3, commit 5.1 regression tests for Ato's review of commit 5 (`d6d077ff`):
/// - Group 1 (High 1 + Low 2): non-secret edits on a device without the Keychain secret never delete synced Keychain
///   secrets or clear `hasSecret` / `LocalSecretFailures`, explicit secret clears/updates work, `duplicateCloud` with a
///   new `objectId` is unaffected, and `CloudModelEditorController` shows missing-secret status on `headerInfoView`.
/// - Group 2 (High 2 + High 3): cold-launch window before initial load and while `.icloud` placeholders are downloading
///   preserves the 6.0 default conversation model, MCP enabled switches, and MCP OAuth tokens (while still cleaning IDs
///   explicitly in `deletedIds`), and runs full purge / default-model check once initial load completes with no pending
///   downloads.
/// - Group 3 (Medium 1 + Medium 2 + Low 1): read-only data area (`format.json` version 99) never mutates Keychain,
///   `LocalSecretFailures`, `enabledStore`, `oauth`, or hides items; delete write failures roll back `localDeletedIds`
///   and restore items in all three managers; MCP `.saveFailed` uses headers copy; case-mismatched delete cleans both
///   original-case and caller-case Keychain accounts.
/// Every data-area test ends with `DataAreaSandbox.finish`.
@Suite(.serialized, .globalAppState)
struct SmallFilesReviewFixesTests {
    typealias F = DataAreaFixtures
    typealias Sandbox = DataAreaSandbox

    /// Spy `KeychainBackend` that can hide reads to simulate an unsynced iCloud Keychain item on another device while
    /// still holding the real synced entry and recording every `delete` call.
    private final class SpySyncKeychainBackend: KeychainBackend, @unchecked Sendable {
        struct EntryKey: Hashable, Sendable {
            let service: String
            let account: String
            let synchronizable: Bool
        }

        private struct State {
            var items: [EntryKey: Data] = [:]
            var hideReads = false
            var forcedWriteError: OSStatus?
            var writeCount = 0
            var deleteCount = 0
            var deletedAccounts: [(service: String, account: String, synchronizable: Bool)] = []
        }

        private let state = OSAllocatedUnfairLock(initialState: State())

        var hideReads: Bool {
            get { state.withLock { $0.hideReads } }
            set { state.withLock { $0.hideReads = newValue } }
        }

        var forcedWriteError: OSStatus? {
            get { state.withLock { $0.forcedWriteError } }
            set { state.withLock { $0.forcedWriteError = newValue } }
        }

        var writeCount: Int { state.withLock { $0.writeCount } }
        var deleteCount: Int { state.withLock { $0.deleteCount } }
        var deletedAccounts: [(service: String, account: String, synchronizable: Bool)] {
            state.withLock { $0.deletedAccounts }
        }

        func resetCounters() {
            state.withLock { s in
                s.writeCount = 0
                s.deleteCount = 0
                s.deletedAccounts = []
            }
        }

        func storedData(service: String, account: String, synchronizable: Bool) -> Data? {
            state.withLock { $0.items[EntryKey(service: service, account: account, synchronizable: synchronizable)] }
        }

        func read(service: String, account: String, synchronizable: Bool) -> Result<Data?, KeychainError> {
            state.withLock { s in
                if s.hideReads { return .success(nil) }
                return .success(s.items[EntryKey(service: service, account: account, synchronizable: synchronizable)])
            }
        }

        func write(_ data: Data, service: String, account: String, synchronizable: Bool, accessible _: String) -> Result<Void, KeychainError> {
            state.withLock { s in
                s.writeCount += 1
                if let err = s.forcedWriteError { return .failure(.osStatus(err)) }
                s.items[EntryKey(service: service, account: account, synchronizable: synchronizable)] = data
                return .success(())
            }
        }

        func delete(service: String, account: String, synchronizable: Bool) -> Result<Void, KeychainError> {
            state.withLock { s in
                s.deleteCount += 1
                s.deletedAccounts.append((service, account, synchronizable))
                s.items.removeValue(forKey: EntryKey(service: service, account: account, synchronizable: synchronizable))
                return .success(())
            }
        }

        func deleteAll(service: String, synchronizable: Bool) -> Result<Void, KeychainError> {
            state.withLock { s in
                s.deleteCount += 1
                s.items = s.items.filter { !($0.key.service == service && $0.key.synchronizable == synchronizable) }
                return .success(())
            }
        }
    }

    private static func makeOAuthToken(endpoint: String) -> MCPOAuthTokenRecord {
        MCPOAuthTokenRecord(
            endpoint: endpoint,
            resource: endpoint,
            issuer: nil,
            accessToken: "oauth-access-token-sample",
            refreshToken: "oauth-refresh-token-sample",
            expiresAt: Date().addingTimeInterval(3600),
            scopes: ["read"],
            clientID: "client-sample",
            tokenEndpoint: "\(endpoint)/token",
        )
    }

    @MainActor
    private static func clearLegacyDBRows() {
        for model in sdb.cloudModelList() { sdb.cloudModelRemove(identifier: model.id) }
        for server in sdb.modelContextServerList() { sdb.modelContextServerRemove(identifier: server.id) }
        for template in sdb.templateList() { sdb.templateMarkDelete(identifier: template.objectId) }
    }

    // MARK: Group 1 — High 1 + Low 2

    @Test @MainActor
    func `non-secret edits with missing local Keychain preserve synced secrets and hasSecret while explicit clears and duplicateCloud work`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        try await Sandbox.withAsync("c51-high1-preserve-secret") { sandbox in
            let setup = try sandbox.setup(sandbox.environment(iCloud: false, syncEnabled: false))
            let area = setup.area
            let spy = SpySyncKeychainBackend()
            let secretStore = SecretStore(backend: spy)

            let origSwitch = ConversationSessionManager.usesConversationFile
            let origRootSource = FDConvSession.packageRootSource
            let origModelSecrets = ModelManager.shared.secretStore
            let origMCPSecrets = MCPService.shared.secretStore
            Self.clearLegacyDBRows()

            FDConvSession.packageRootSource = .init(resolve: { area.conversationsURL }, state: { .ready(area.conversationsURL) })
            ConversationSessionManager.usesConversationFile = { true }
            await SmallFilesCoordinator.shared.activate(area: area, secretStore: secretStore)
            let cleanup: @MainActor () async -> Void = {
                await SmallFilesCoordinator.shared.deactivate()
                ModelManager.shared.secretStore = origModelSecrets
                MCPService.shared.secretStore = origMCPSecrets
                ConversationSessionManager.usesConversationFile = origSwitch
                FDConvSession.packageRootSource = origRootSource
                ModelManager.shared.cloudModels.send(ModelManager.shared.scanCloudModels())
                MCPService.shared.updateFromDatabase()
                ChatTemplateManager.shared.reloadFromStorage()
            }

            do {
                let ts = Date(timeIntervalSince1970: 1_736_000_000)
                let remoteModelId = UUID().uuidString
                let headerOnlyModelId = UUID().uuidString
                let saveFailedModelId = UUID().uuidString
                let remoteMCPId = UUID().uuidString

                // Seed real synced Keychain items as if saved by Device A.
                try secretStore.writeModelSecret(
                    ModelSecret(token: "device-a-bearer-01", headers: ["X-Org": "org-a"]),
                    for: remoteModelId,
                )
                try secretStore.writeModelSecret(
                    ModelSecret(token: "", headers: ["X-Custom-Auth": "header-only-cred-02"]),
                    for: headerOnlyModelId,
                )
                try secretStore.writeMCPHeader(#"{"Authorization":"Bearer device-a-mcp-03"}"#, for: remoteMCPId)

                // Seed corresponding `.fdmodel` and `.fdmcp` files with `hasSecret == true`.
                try SmallFileStore.save(CloudModelFile(
                    objectId: remoteModelId, deviceId: "device-a", model_identifier: "remote/m1",
                    model_list_endpoint: "", creation: ts, modified: ts,
                    endpoint: "https://remote.invalid/v1/chat/completions",
                    capabilities: [.tool], context: .medium_64k, name: "Original Model",
                    modifiedMs: 1_736_000_000_000, hasSecret: true,
                ), in: area)
                try SmallFileStore.save(CloudModelFile(
                    objectId: headerOnlyModelId, deviceId: "device-a", model_identifier: "remote/hdr-only",
                    model_list_endpoint: "", creation: ts, modified: ts,
                    endpoint: "https://header-only.invalid/v1/chat/completions",
                    name: "Header Only Model", modifiedMs: 1_736_000_000_000, hasSecret: true,
                ), in: area)
                try SmallFileStore.save(CloudModelFile(
                    objectId: saveFailedModelId, deviceId: "device-b", model_identifier: "local/failed-kc",
                    model_list_endpoint: "", creation: ts, modified: ts,
                    endpoint: "https://failed.invalid/v1/chat/completions",
                    name: "Save Failed Model", modifiedMs: 1_736_000_000_000, hasSecret: true,
                ), in: area)
                try LocalSecretFailures.recordFailure(
                    kind: .model, id: saveFailedModelId, in: LocalSecretFailures.fileURL(for: area),
                )
                try SmallFileStore.save(MCPServerFile(
                    objectId: remoteMCPId, deviceId: "device-a", name: "Original MCP",
                    endpoint: "https://remote-mcp.invalid/mcp", timeout: 60,
                    toolsEnabled: .init(value: ["search": true]),
                    creation: ts, modified: ts, modifiedMs: 1_736_000_000_000, hasSecret: true,
                ), in: area)

                // Simulate Device B before iCloud Keychain has delivered the synced items.
                spy.resetCounters()
                spy.hideReads = true
                await SmallFilesCoordinator.shared.reloadNow()

                #expect(ModelManager.shared.cloudModelSecretStatus(for: remoteModelId) == .missingOnDevice)
                #expect(ModelManager.shared.cloudModelSecretStatus(for: headerOnlyModelId) == .missingOnDevice)
                #expect(ModelManager.shared.cloudModelSecretStatus(for: saveFailedModelId) == .saveFailed)
                #expect(MCPService.shared.mcpSecretStatus(for: remoteMCPId) == .missingOnDevice)

                // Low 2: custom-header-only model shows missing-secret status on headerInfoView too (not "Not Configured").
                let missingMsg = try #require(ModelManager.shared.missingSecretMessage(forCloudModel: headerOnlyModelId))
                let headerOnlyEditor = CloudModelEditorController(identifier: headerOnlyModelId)
                headerOnlyEditor.loadViewIfNeeded()
                #expect(headerOnlyEditor.tokenInfoView?.value == missingMsg)
                #expect(headerOnlyEditor.headerInfoView?.value == missingMsg)

                let writesBeforeNonSecretEdits = spy.writeCount
                let deletesBeforeNonSecretEdits = spy.deleteCount

                // 1. Non-secret edits on remote `.fdmodel` (nickname, capabilities, response format).
                ModelManager.shared.editCloudModel(identifier: remoteModelId) {
                    $0.update(\.name, to: "Renamed On Device B")
                    $0.assign(\.capabilities, to: [.tool, .visual])
                    $0.update(\.response_format, to: .responses)
                }
                // Non-secret edit on `.saveFailed` model must also preserve `LocalSecretFailures` and `hasSecret`.
                ModelManager.shared.editCloudModel(identifier: saveFailedModelId) {
                    $0.update(\.name, to: "Renamed While Save Failed")
                }
                // 2. Non-secret edits on remote `.fdmcp` (name, timeout, tool toggle).
                MCPService.shared.edit(identifier: remoteMCPId) {
                    $0.update(\.name, to: "Renamed MCP On B")
                    $0.update(\.timeout, to: 120)
                    $0.update(\.toolsEnabled, to: .init(value: ["search": false]))
                }
                await SmallFilesCoordinator.shared.waitForPendingWrites()

                // Assert ZERO Keychain writes or deletes happened!
                #expect(spy.writeCount == writesBeforeNonSecretEdits, "non-secret edits must not rewrite Keychain")
                #expect(spy.deleteCount == deletesBeforeNonSecretEdits, "non-secret edits must NEVER delete synced Keychain secrets")

                // Assert disk files retain `hasSecret == true` and updated non-secret fields!
                let reloadedModel = try #require(SmallFileStore.loadOne(CloudModelFile.self, id: remoteModelId, in: area))
                #expect(reloadedModel.name == "Renamed On Device B")
                #expect(reloadedModel.capabilities == [.tool, .visual])
                #expect(reloadedModel.response_format == .responses)
                #expect(reloadedModel.hasSecret == true)

                let reloadedSaveFailed = try #require(SmallFileStore.loadOne(CloudModelFile.self, id: saveFailedModelId, in: area))
                #expect(reloadedSaveFailed.name == "Renamed While Save Failed" && reloadedSaveFailed.hasSecret == true)
                #expect(LocalSecretFailures.hasFailure(kind: .model, id: saveFailedModelId, in: LocalSecretFailures.fileURL(for: area)))
                #expect(ModelManager.shared.cloudModelSecretStatus(for: saveFailedModelId) == .saveFailed)

                let reloadedMCP = try #require(SmallFileStore.loadOne(MCPServerFile.self, id: remoteMCPId, in: area))
                #expect(reloadedMCP.name == "Renamed MCP On B" && reloadedMCP.timeout == 120)
                #expect(reloadedMCP.toolsEnabled == .init(value: ["search": false]))
                #expect(reloadedMCP.hasSecret == true)

                // 3. `duplicateCloud` (new `objectId`) computes `hasSecret` normally and never deletes original secret.
                let duplicated = try #require(ModelActions.duplicateCloud(identifier: remoteModelId, insertCopy: true))
                await ModelManager.shared.waitForPendingCloudModelWrites()
                #expect(duplicated.id != remoteModelId)
                let duplicatedFile = try #require(SmallFileStore.loadOne(CloudModelFile.self, id: duplicated.id, in: area))
                #expect(duplicatedFile.hasSecret == false)
                #expect(!spy.deletedAccounts.contains { $0.account == remoteModelId })

                // 4. Delayed Keychain arrival: Device A's real synced secrets are STILL intact!
                spy.hideReads = false
                #expect(ModelManager.shared.cloudModel(identifier: remoteModelId)?.token == "device-a-bearer-01")
                #expect(ModelManager.shared.cloudModel(identifier: remoteModelId)?.headers == ["X-Org": "org-a"])
                #expect(MCPService.shared.server(with: remoteMCPId)?.header == #"{"Authorization":"Bearer device-a-mcp-03"}"#)

                // Low 2 recovery: once custom-header-only secret arrives, token shows "Not Configured" and header shows "Configured".
                headerOnlyEditor.refreshSecretIndicators()
                #expect(headerOnlyEditor.tokenInfoView?.value == String(localized: "Not Configured"))
                #expect(headerOnlyEditor.headerInfoView?.value == String(localized: "Configured"))

                // 5. Explicit secret clear when secret IS on device deletes Keychain and sets `hasSecret == false`.
                ModelManager.shared.editCloudModel(identifier: remoteModelId) {
                    $0.update(\.token, to: "")
                    $0.update(\.headers, to: [:])
                }
                await ModelManager.shared.waitForPendingCloudModelWrites()
                #expect(spy.storedData(service: SecretStore.modelSecretService, account: remoteModelId, synchronizable: true) == nil)
                #expect(SmallFileStore.loadOne(CloudModelFile.self, id: remoteModelId, in: area)?.hasSecret == false)
                #expect(ModelManager.shared.cloudModelSecretStatus(for: remoteModelId) == .available)

                // 6. Explicit secret clear from editor (`updatesSecrets: true`) when Keychain is nil / saveFailed clears both
                //    Keychain, `LocalSecretFailures`, and `hasSecret`.
                spy.hideReads = true
                ModelManager.shared.editCloudModel(identifier: saveFailedModelId, updatesSecrets: true) {
                    $0.update(\.token, to: "")
                    $0.update(\.headers, to: [:])
                }
                MCPService.shared.edit(identifier: remoteMCPId, updatesSecrets: true) {
                    $0.update(\.header, to: "")
                }
                await SmallFilesCoordinator.shared.waitForPendingWrites()

                spy.hideReads = false
                #expect(!LocalSecretFailures.hasFailure(kind: .model, id: saveFailedModelId, in: LocalSecretFailures.fileURL(for: area)))
                #expect(SmallFileStore.loadOne(CloudModelFile.self, id: saveFailedModelId, in: area)?.hasSecret == false)
                #expect(ModelManager.shared.cloudModelSecretStatus(for: saveFailedModelId) == .available)
                #expect(spy.storedData(service: SecretStore.mcpHeaderService, account: remoteMCPId, synchronizable: true) == nil)
                #expect(SmallFileStore.loadOne(MCPServerFile.self, id: remoteMCPId, in: area)?.hasSecret == false)
                #expect(MCPService.shared.mcpSecretStatus(for: remoteMCPId) == .available)

                // 7. Explicit secret replacement while missing on device writes Keychain and keeps `hasSecret == true`.
                ModelManager.shared.editCloudModel(identifier: remoteModelId, updatesSecrets: true) {
                    $0.update(\.token, to: "replacement-tok-99")
                }
                MCPService.shared.edit(identifier: remoteMCPId, updatesSecrets: true) {
                    $0.update(\.header, to: #"{"Authorization":"Bearer replacement-mcp-99"}"#)
                }
                await SmallFilesCoordinator.shared.waitForPendingWrites()
                #expect(secretStore.readModelSecret(for: remoteModelId)?.token == "replacement-tok-99")
                #expect(SmallFileStore.loadOne(CloudModelFile.self, id: remoteModelId, in: area)?.hasSecret == true)
                #expect(secretStore.readMCPHeader(for: remoteMCPId) == #"{"Authorization":"Bearer replacement-mcp-99"}"#)
                #expect(SmallFileStore.loadOne(MCPServerFile.self, id: remoteMCPId, in: area)?.hasSecret == true)
            } catch {
                await cleanup()
                throw error
            }
            await cleanup()
        }
    }

    // MARK: Group 2 — High 2 & High 3

    @Test @MainActor
    func `cold launch and downloading placeholders preserve default model, MCP enabled switches, and OAuth tokens until fully loaded`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        try await Sandbox.withAsync("c51-high23-cold-launch-downloading") { sandbox in
            let downloads = DataAreaNotes<String>()
            let area = ICloudDataArea(
                rootURL: sandbox.container.appendingPathComponent("FlowDown", isDirectory: true),
                identity: DataAreaChooser.identity(token: Sandbox.tokenA),
                versions: FakeVersionProvider(),
                download: { url in downloads.add(url.lastPathComponent) },
            )
            try sandbox.directories.prepare()
            for folder in [area.conversationsURL, area.deletedURL, area.modelsURL, area.mcpURL, area.templatesURL] {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            }
            sandbox.register(area)
            DataAreaRegistry.registerLocalState(sandbox.directories.local, forConversationsRoot: area.conversationsURL)

            let backend = FakeKeychainBackend()
            let secretStore = SecretStore(backend: backend)

            let suiteName = "fd6.c51.enabled.\(UUID().uuidString)"
            let isolatedDefaults = try #require(UserDefaults(suiteName: suiteName))
            let isolatedEnabled = MCPServerDeviceEnabledStore(defaults: isolatedDefaults, key: "MCP.Enabled.Test")
            let oauthMemStore = MCPOAuthMemoryStore()
            let oauthMgr = MCPOAuthManager(store: oauthMemStore, presenter: MCPOAuthWebPresenter())

            let origSwitch = ConversationSessionManager.usesConversationFile
            let origRootSource = FDConvSession.packageRootSource
            let origModelSecrets = ModelManager.shared.secretStore
            let origMCPSecrets = MCPService.shared.secretStore
            let origEnabled = MCPService.shared.enabledStore
            let origOAuth = MCPService.shared.oauth
            let origFactory = MCPService.shared.connectionFactory
            let origDefaultModel = ModelManager.ModelIdentifier.defaultModelForConversation
            Self.clearLegacyDBRows()
            MCPService.shared.connectionFactory = { _ in MCPTestSpy() }

            let cleanup: @MainActor () async -> Void = {
                await SmallFilesCoordinator.shared.deactivate()
                ModelManager.shared.secretStore = origModelSecrets
                MCPService.shared.secretStore = origMCPSecrets
                MCPService.shared.enabledStore = origEnabled
                MCPService.shared.oauth = origOAuth
                MCPService.shared.connectionFactory = origFactory
                ConversationSessionManager.usesConversationFile = origSwitch
                FDConvSession.packageRootSource = origRootSource
                ModelManager.ModelIdentifier.defaultModelForConversation = origDefaultModel
                ModelManager.shared.cloudModels.send(ModelManager.shared.scanCloudModels())
                MCPService.shared.updateFromDatabase()
                ChatTemplateManager.shared.reloadFromStorage()
                isolatedDefaults.removePersistentDomain(forName: suiteName)
            }

            do {
                let ts = Date(timeIntervalSince1970: 1_736_100_000)
                let liveModelId = UUID().uuidString
                let downloadingModelId = UUID().uuidString
                let deletedModelId = UUID().uuidString
                let liveMCPId = UUID().uuidString
                let downloadingMCPId = UUID().uuidString
                let deletedMCPId = UUID().uuidString
                let orphanMCPId = UUID().uuidString

                // Populate disk files: downloaded items, `.icloud` placeholders, and explicit `Deleted/` markers.
                try SmallFileStore.save(CloudModelFile(
                    objectId: liveModelId, deviceId: "dev", model_identifier: "six/live-model",
                    model_list_endpoint: "", creation: ts, modified: ts,
                    endpoint: "https://live.invalid/v1/chat/completions",
                    name: "Live 6.0 Model", modifiedMs: 1_736_100_000_000, hasSecret: false,
                ), in: area)
                let downloadingModelURL = SmallFileKind.model.fileURL(in: area, id: downloadingModelId)
                let downloadingModelPlaceholder = try F.placeholder(for: downloadingModelURL)
                try DataAreaFiles.writeSmallFile(Data(), to: SmallFileKind.model.markerURL(in: area, id: deletedModelId))

                try SmallFileStore.save(MCPServerFile(
                    objectId: liveMCPId, deviceId: "dev", name: "Live 6.0 MCP",
                    endpoint: "https://live-mcp.invalid/mcp",
                    creation: ts, modified: ts, modifiedMs: 1_736_100_000_000, hasSecret: false,
                ), in: area)
                let downloadingMCPURL = SmallFileKind.mcp.fileURL(in: area, id: downloadingMCPId)
                let downloadingMCPPlaceholder = try F.placeholder(for: downloadingMCPURL)
                try DataAreaFiles.writeSmallFile(Data(), to: SmallFileKind.mcp.markerURL(in: area, id: deletedMCPId))

                // --- Phase 1: Cold-launch window BEFORE initial small-file load completes ---
                await SmallFilesCoordinator.shared.deactivate()
                ModelManager.shared.secretStore = secretStore
                MCPService.shared.secretStore = secretStore
                MCPService.shared.enabledStore = isolatedEnabled
                MCPService.shared.oauth = oauthMgr

                ConversationSessionManager.usesConversationFile = { true }
                FDConvSession.packageRootSource = .init(resolve: { area.conversationsURL }, state: { .opening })
                ModelManager.shared.resetDataAreaState()
                MCPService.shared.resetDataAreaState()

                ModelManager.ModelIdentifier.defaultModelForConversation = liveModelId
                for id in [liveMCPId, downloadingMCPId, deletedMCPId, orphanMCPId] {
                    MCPService.shared.setEnabled(true, for: id)
                    oauthMemStore.setTokens(Self.makeOAuthToken(endpoint: "https://\(id.lowercased()).invalid/mcp"), for: id)
                }

                // Trigger cold-launch checks while data area is `.opening` (before initial load).
                ModelManager.shared.checkDefaultModels()
                MCPService.shared.purgeOrphanedEnabledStates()
                MCPService.shared.purgeOrphanedAuthorization()
                try await Task.sleep(for: .milliseconds(100))

                #expect(ModelManager.ModelIdentifier.defaultModelForConversation == liveModelId, "cold launch must not clear 6.0 default model")
                for id in [liveMCPId, downloadingMCPId, deletedMCPId, orphanMCPId] {
                    #expect(MCPService.shared.isEnabled(for: id), "cold launch must not wipe MCP enabled state for \(id)")
                    #expect(oauthMemStore.tokens(for: id) != nil, "cold launch must not wipe MCP OAuth token for \(id)")
                }

                // Also test when `rootState()` is already `.ready` but initial small-file load has NOT adopted yet.
                FDConvSession.packageRootSource = .init(resolve: { area.conversationsURL }, state: { .ready(area.conversationsURL) })
                ModelManager.shared.checkDefaultModels()
                MCPService.shared.purgeOrphanedEnabledStates()
                MCPService.shared.purgeOrphanedAuthorization()
                try await Task.sleep(for: .milliseconds(100))

                #expect(ModelManager.ModelIdentifier.defaultModelForConversation == liveModelId)
                #expect(MCPService.shared.isEnabled(for: liveMCPId) && oauthMemStore.tokens(for: liveMCPId) != nil)

                // --- Phase 2: Initial load completes WHILE `.icloud` placeholders are still downloading ---
                await SmallFilesCoordinator.shared.activate(area: area, secretStore: secretStore)
                #expect(ModelManager.shared.cloudDataArea.hasCompletedInitialLoad)
                #expect(!ModelManager.shared.cloudDataArea.downloadingFiles.isEmpty)
                #expect(MCPService.shared.mcpDataArea.hasCompletedInitialLoad)
                #expect(!MCPService.shared.mcpDataArea.downloadingFiles.isEmpty)

                // Explicitly deleted MCP server IS cleaned up even while other `.fdmcp` files are downloading.
                #expect(!MCPService.shared.isEnabled(for: deletedMCPId), "deleted MCP enabled state cleaned during downloading")
                try await ConvTest.waitUntil(timeout: .seconds(5)) {
                    oauthMemStore.tokens(for: deletedMCPId) == nil
                }
                // Live, downloading, and non-deleted servers keep their enabled switches and OAuth tokens while downloading!
                for id in [liveMCPId, downloadingMCPId, orphanMCPId] {
                    #expect(MCPService.shared.isEnabled(for: id), "downloading window preserves enabled state for \(id)")
                    #expect(oauthMemStore.tokens(for: id) != nil, "downloading window preserves OAuth token for \(id)")
                }

                // Default model pointing to an explicitly deleted model IS cleared; pointing to downloading model is preserved!
                ModelManager.ModelIdentifier.defaultModelForConversation = deletedModelId
                ModelManager.shared.checkDefaultModels()
                #expect(ModelManager.ModelIdentifier.defaultModelForConversation == "", "explicitly deleted default model is cleared")

                ModelManager.ModelIdentifier.defaultModelForConversation = downloadingModelId
                ModelManager.shared.checkDefaultModels()
                #expect(ModelManager.ModelIdentifier.defaultModelForConversation == downloadingModelId, "downloading default model is preserved")

                // --- Phase 3: Downloads finish (`downloadingFiles` becomes empty) ---
                try FileManager.default.removeItem(at: downloadingModelPlaceholder)
                try FileManager.default.removeItem(at: downloadingMCPPlaceholder)
                try SmallFileStore.save(CloudModelFile(
                    objectId: downloadingModelId, deviceId: "dev", model_identifier: "six/downloaded-model",
                    model_list_endpoint: "", creation: ts, modified: ts,
                    endpoint: "https://downloaded.invalid/v1/chat/completions",
                    name: "Downloaded 6.0 Model", modifiedMs: 1_736_100_005_000, hasSecret: false,
                ), in: area)
                try SmallFileStore.save(MCPServerFile(
                    objectId: downloadingMCPId, deviceId: "dev", name: "Downloaded 6.0 MCP",
                    endpoint: "https://downloaded-mcp.invalid/mcp",
                    creation: ts, modified: ts, modifiedMs: 1_736_100_005_000, hasSecret: false,
                ), in: area)

                await SmallFilesCoordinator.shared.reloadNow()
                #expect(ModelManager.shared.cloudDataArea.downloadingFiles.isEmpty)
                #expect(MCPService.shared.mcpDataArea.downloadingFiles.isEmpty)

                // Now real orphans ARE purged, while downloaded 6.0 servers keep their enabled switches and OAuth tokens!
                #expect(!MCPService.shared.isEnabled(for: orphanMCPId), "orphan MCP enabled state purged once downloads complete")
                try await ConvTest.waitUntil(timeout: .seconds(5)) {
                    oauthMemStore.tokens(for: orphanMCPId) == nil
                }
                for id in [liveMCPId, downloadingMCPId] {
                    #expect(MCPService.shared.isEnabled(for: id))
                    #expect(oauthMemStore.tokens(for: id) != nil)
                }

                // Downloaded default model stays valid, while a missing default model is cleared automatically by reload.
                #expect(ModelManager.ModelIdentifier.defaultModelForConversation == downloadingModelId)
                ModelManager.ModelIdentifier.defaultModelForConversation = "non-existent-model-id"
                #expect(ModelManager.ModelIdentifier.defaultModelForConversation == "")

                // Verify transitioning from downloading -> empty automatically clears a non-existent default model on adoptDataAreaLoad.
                let extraPlaceholder = try F.placeholder(for: SmallFileKind.model.fileURL(in: area, id: UUID().uuidString))
                await SmallFilesCoordinator.shared.reloadNow(kinds: [.model])
                #expect(!ModelManager.shared.cloudDataArea.downloadingFiles.isEmpty)
                ModelManager.ModelIdentifier.defaultModelForConversation = "ghost-model-id"
                #expect(ModelManager.ModelIdentifier.defaultModelForConversation == "ghost-model-id")
                try FileManager.default.removeItem(at: extraPlaceholder)
                await SmallFilesCoordinator.shared.reloadNow(kinds: [.model])
                #expect(ModelManager.shared.cloudDataArea.downloadingFiles.isEmpty)
                #expect(ModelManager.ModelIdentifier.defaultModelForConversation == "", "adoptDataAreaLoad clears missing default once downloading finishes")
            } catch {
                await cleanup()
                throw error
            }
            await cleanup()
        }
    }

    // MARK: Group 3 — Medium 1 + Medium 2 + Low 1

    @Test @MainActor
    func `read-only area blocks mutations without touching secrets or state, delete errors roll back, MCP copy matches headers, and case-insensitive delete cleans Keychain`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()

        // --- Part A: Read-only data area (`format.json` version 99) ---
        try await Sandbox.withAsync("c51-med1-readonly") { sandbox in
            let initialSetup = try sandbox.setup(sandbox.environment(iCloud: false, syncEnabled: false))
            let writableArea = initialSetup.area
            let backend = FakeKeychainBackend()
            let secretStore = SecretStore(backend: backend)

            let ts = Date(timeIntervalSince1970: 1_736_200_000)
            let modelId = UUID().uuidString
            let mcpId = UUID().uuidString
            let templateId = UUID()

            try secretStore.writeModelSecret(ModelSecret(token: "ro-model-tok", headers: [:]), for: modelId)
            try secretStore.writeMCPHeader(#"{"Authorization":"Bearer ro-mcp-hdr"}"#, for: mcpId)
            try LocalSecretFailures.recordFailure(kind: .model, id: "ro-failure-id", in: LocalSecretFailures.fileURL(for: writableArea))
            try SmallFileStore.save(CloudModelFile(
                objectId: modelId, deviceId: "dev", model_identifier: "ro/m1",
                model_list_endpoint: "", creation: ts, modified: ts,
                endpoint: "https://ro.invalid/v1/chat/completions",
                name: "RO Model", modifiedMs: 1_736_200_000_000, hasSecret: true,
            ), in: writableArea)
            try SmallFileStore.save(MCPServerFile(
                objectId: mcpId, deviceId: "dev", name: "RO MCP",
                endpoint: "https://ro-mcp.invalid/mcp",
                creation: ts, modified: ts, modifiedMs: 1_736_200_000_000, hasSecret: true,
            ), in: writableArea)
            try SmallFileStore.save(ChatTemplateFile(
                id: templateId, name: "RO Template", avatar: Data([1]), prompt: "RO Prompt",
                inheritApplicationPrompt: true, deviceId: "dev", sortIndex: 0,
                creation: ts, modified: ts, modifiedMs: 1_736_200_000_000,
            ), in: writableArea)

            // Upgrade `format.json` to future version 99 and re-open so DataAreaSetup yields `.readOnly(formatVersion: 99)`.
            try Data(#"{"version":99}"#.utf8).write(to: writableArea.formatURL, options: .atomic)
            DataAreaRegistry.unregister(writableArea)
            let readOnlySetup = try sandbox.setup(sandbox.environment(iCloud: false, syncEnabled: false))
            let roArea = readOnlySetup.area
            #expect(roArea.access == .readOnly(formatVersion: 99))

            let suiteName = "fd6.c51.ro.\(UUID().uuidString)"
            let isolatedDefaults = try #require(UserDefaults(suiteName: suiteName))
            let isolatedEnabled = MCPServerDeviceEnabledStore(defaults: isolatedDefaults, key: "MCP.Enabled.RO")
            let oauthMemStore = MCPOAuthMemoryStore()
            let oauthMgr = MCPOAuthManager(store: oauthMemStore, presenter: MCPOAuthWebPresenter())

            let origSwitch = ConversationSessionManager.usesConversationFile
            let origRootSource = FDConvSession.packageRootSource
            let origModelSecrets = ModelManager.shared.secretStore
            let origMCPSecrets = MCPService.shared.secretStore
            let origEnabled = MCPService.shared.enabledStore
            let origOAuth = MCPService.shared.oauth
            let origFactory = MCPService.shared.connectionFactory
            Self.clearLegacyDBRows()

            MCPService.shared.connectionFactory = { _ in MCPTestSpy() }
            MCPService.shared.enabledStore = isolatedEnabled
            MCPService.shared.oauth = oauthMgr
            MCPService.shared.setEnabled(true, for: mcpId)
            oauthMemStore.setTokens(Self.makeOAuthToken(endpoint: "https://ro-mcp.invalid/mcp"), for: mcpId)
            FDConvSession.packageRootSource = .init(resolve: { roArea.conversationsURL }, state: { .ready(roArea.conversationsURL) })
            ConversationSessionManager.usesConversationFile = { true }
            await SmallFilesCoordinator.shared.activate(area: roArea, secretStore: secretStore)
            let cleanupRO: @MainActor () async -> Void = {
                await SmallFilesCoordinator.shared.deactivate()
                ModelManager.shared.secretStore = origModelSecrets
                MCPService.shared.secretStore = origMCPSecrets
                MCPService.shared.enabledStore = origEnabled
                MCPService.shared.oauth = origOAuth
                MCPService.shared.connectionFactory = origFactory
                ConversationSessionManager.usesConversationFile = origSwitch
                FDConvSession.packageRootSource = origRootSource
                ModelManager.shared.cloudModels.send(ModelManager.shared.scanCloudModels())
                MCPService.shared.updateFromDatabase()
                ChatTemplateManager.shared.reloadFromStorage()
                isolatedDefaults.removePersistentDomain(forName: suiteName)
            }

            let diskBefore = Sandbox.snapshot(of: roArea.rootURL)
            let writesBefore = backend.writeCount
            let deletesBefore = backend.deleteCount

            // Attempt saves, edits, reorders, and deletes across all three managers on the read-only area.
            ModelManager.shared.insertCloudModel(CloudModel(deviceId: "dev", model_identifier: "blocked", endpoint: "https://x.invalid", token: "blocked-tok"))
            ModelManager.shared.editCloudModel(identifier: modelId, updatesSecrets: true) {
                $0.update(\.name, to: "Should Not Change")
                $0.update(\.token, to: "should-not-write")
            }
            ModelManager.shared.removeCloudModel(identifier: modelId)

            let blockedCreatedMCP = MCPService.shared.create {
                $0.update(\.name, to: "Blocked MCP")
                $0.update(\.endpoint, to: "https://blocked.invalid/mcp")
                $0.update(\.header, to: "Bearer blocked")
                $0.update(\.isEnabled, to: true)
            }
            MCPService.shared.edit(identifier: mcpId, updatesSecrets: true) {
                $0.update(\.name, to: "Should Not Change")
                $0.update(\.endpoint, to: "https://changed.invalid/mcp")
                $0.update(\.header, to: "")
            }
            MCPService.shared.remove(mcpId)

            ChatTemplateManager.shared.addTemplate(ChatTemplate(id: UUID(), name: "Blocked Template", avatar: Data([2]), prompt: "Blocked", inheritApplicationPrompt: true))
            ChatTemplateManager.shared.update(ChatTemplate(id: templateId, name: "Should Not Change", avatar: Data([1]), prompt: "Changed", inheritApplicationPrompt: true))
            ChatTemplateManager.shared.reorderTemplates([templateId])
            ChatTemplateManager.shared.remove(for: templateId)

            // Direct `SmallFileStore.delete` must also fail with `.readOnly` BEFORE touching Keychain!
            F.expectReadOnly("SmallFileStore.delete on read-only area") {
                try SmallFileStore.delete(id: modelId, kind: .model, in: roArea, secretStore: secretStore)
            }

            await SmallFilesCoordinator.shared.waitForPendingWrites()

            #expect(backend.writeCount == writesBefore && backend.deleteCount == deletesBefore, "read-only operations never touch Keychain")
            #expect(secretStore.readModelSecret(for: modelId)?.token == "ro-model-tok")
            #expect(secretStore.readMCPHeader(for: mcpId) == #"{"Authorization":"Bearer ro-mcp-hdr"}"#)
            #expect(LocalSecretFailures.hasFailure(kind: .model, id: "ro-failure-id", in: LocalSecretFailures.fileURL(for: roArea)))
            #expect(MCPService.shared.isEnabled(for: mcpId) && !MCPService.shared.isEnabled(for: blockedCreatedMCP.id))
            #expect(oauthMemStore.tokens(for: mcpId) != nil)
            #expect(ModelManager.shared.cloudModel(identifier: modelId)?.name == "RO Model")
            #expect(MCPService.shared.server(with: mcpId)?.name == "RO MCP")
            #expect(ChatTemplateManager.shared.template(for: templateId)?.name == "RO Template")
            #expect(Sandbox.snapshot(of: roArea.rootURL) == diskBefore, "read-only data area bytes unchanged")
            await cleanupRO()
        }

        // --- Part B + C + D: Delete failure rollback, MCP `.saveFailed` headers copy, and Low 1 case-mismatch Keychain cleanup ---
        try await Sandbox.withAsync("c51-med12-low1") { sandbox in
            let setup = try sandbox.setup(sandbox.environment(iCloud: false, syncEnabled: false))
            let area = setup.area
            let backend = FakeKeychainBackend()
            let secretStore = SecretStore(backend: backend)

            let suiteName = "fd6.c51.rollback.\(UUID().uuidString)"
            let isolatedDefaults = try #require(UserDefaults(suiteName: suiteName))
            let isolatedEnabled = MCPServerDeviceEnabledStore(defaults: isolatedDefaults, key: "MCP.Enabled.Rollback")
            let oauthMemStore = MCPOAuthMemoryStore()
            let oauthMgr = MCPOAuthManager(store: oauthMemStore, presenter: MCPOAuthWebPresenter())

            let origSwitch = ConversationSessionManager.usesConversationFile
            let origRootSource = FDConvSession.packageRootSource
            let origModelSecrets = ModelManager.shared.secretStore
            let origMCPSecrets = MCPService.shared.secretStore
            let origEnabled = MCPService.shared.enabledStore
            let origOAuth = MCPService.shared.oauth
            let origFactory = MCPService.shared.connectionFactory
            Self.clearLegacyDBRows()

            MCPService.shared.connectionFactory = { _ in MCPTestSpy() }
            MCPService.shared.enabledStore = isolatedEnabled
            MCPService.shared.oauth = oauthMgr
            FDConvSession.packageRootSource = .init(resolve: { area.conversationsURL }, state: { .ready(area.conversationsURL) })
            ConversationSessionManager.usesConversationFile = { true }
            await SmallFilesCoordinator.shared.activate(area: area, secretStore: secretStore)
            let cleanupRB: @MainActor () async -> Void = {
                await SmallFilesCoordinator.shared.deactivate()
                ModelManager.shared.secretStore = origModelSecrets
                MCPService.shared.secretStore = origMCPSecrets
                MCPService.shared.enabledStore = origEnabled
                MCPService.shared.oauth = origOAuth
                MCPService.shared.connectionFactory = origFactory
                ConversationSessionManager.usesConversationFile = origSwitch
                FDConvSession.packageRootSource = origRootSource
                ModelManager.shared.cloudModels.send(ModelManager.shared.scanCloudModels())
                MCPService.shared.updateFromDatabase()
                ChatTemplateManager.shared.reloadFromStorage()
                isolatedDefaults.removePersistentDomain(forName: suiteName)
            }

            do {
                // Create one item of each kind on the writable area.
                let model = CloudModel(deviceId: "dev", model_identifier: "rb/model", endpoint: "https://rb.invalid", token: "rb-tok", name: "Rollback Model")
                ModelManager.shared.insertCloudModel(model)
                let server = MCPService.shared.create {
                    $0.update(\.name, to: "Rollback MCP")
                    $0.update(\.endpoint, to: "https://rb-mcp.invalid/mcp")
                    $0.update(\.header, to: #"{"Authorization":"Bearer rb-mcp-hdr"}"#)
                    $0.update(\.isEnabled, to: true)
                }
                oauthMemStore.setTokens(Self.makeOAuthToken(endpoint: "https://rb-mcp.invalid/mcp"), for: server.id)
                let template = ChatTemplate(id: UUID(), name: "Rollback Template", avatar: Data([3]), prompt: "RB Prompt", inheritApplicationPrompt: true)
                ChatTemplateManager.shared.addTemplate(template)
                await SmallFilesCoordinator.shared.waitForPendingWrites()

                // Inject real disk write errors on `SmallFileStore.delete` by placing directories at the marker paths (rename -> EISDIR).
                let modelMarkerBlocker = SmallFileKind.model.markerURL(in: area, id: model.id)
                let mcpMarkerBlocker = SmallFileKind.mcp.markerURL(in: area, id: server.id)
                let templateMarkerBlocker = SmallFileKind.template.markerURL(in: area, id: template.id.uuidString)
                for blocker in [modelMarkerBlocker, mcpMarkerBlocker, templateMarkerBlocker] {
                    try FileManager.default.createDirectory(at: blocker, withIntermediateDirectories: true)
                }
                defer {
                    for blocker in [modelMarkerBlocker, mcpMarkerBlocker, templateMarkerBlocker] {
                        try? FileManager.default.removeItem(at: blocker)
                    }
                }

                ModelManager.shared.removeCloudModel(identifier: model.id)
                MCPService.shared.remove(server.id)
                ChatTemplateManager.shared.remove(for: template.id)
                await SmallFilesCoordinator.shared.waitForPendingWrites()

                // All three managers must clear `localDeletedIds` and restore the undeleted items in published state!
                try await ConvTest.waitUntil(timeout: .seconds(5)) {
                    ModelManager.shared.cloudModels.value.contains { $0.id == model.id }
                        && MCPService.shared.servers.value.contains { $0.id == server.id }
                        && ChatTemplateManager.shared.templates[template.id] != nil
                }
                #expect(secretStore.readModelSecret(for: model.id)?.token == "rb-tok", "failed delete leaves model Keychain intact")
                #expect(secretStore.readMCPHeader(for: server.id) == #"{"Authorization":"Bearer rb-mcp-hdr"}"#, "failed delete leaves MCP Keychain intact")
                #expect(MCPService.shared.isEnabled(for: server.id), "failed delete leaves MCP enabled state intact")
                #expect(oauthMemStore.tokens(for: server.id) != nil, "failed delete leaves MCP OAuth tokens intact")

                // Remove blockers -> delete now succeeds and cleans up enabledStore + OAuth + Keychain.
                for blocker in [modelMarkerBlocker, mcpMarkerBlocker, templateMarkerBlocker] {
                    try FileManager.default.removeItem(at: blocker)
                }
                ModelManager.shared.removeCloudModel(identifier: model.id)
                MCPService.shared.remove(server.id)
                ChatTemplateManager.shared.remove(for: template.id)
                await SmallFilesCoordinator.shared.waitForPendingWrites()
                #expect(secretStore.readModelSecret(for: model.id) == nil)
                #expect(secretStore.readMCPHeader(for: server.id) == nil)
                #expect(!MCPService.shared.isEnabled(for: server.id))
                #expect(oauthMemStore.tokens(for: server.id) == nil)

                // Medium 2: MCP Keychain save failure uses headers wording (never API key wording, zero middle dots).
                backend.forcedWriteError = errSecIO
                let failMCP = MCPService.shared.create {
                    $0.update(\.name, to: "Fail Header MCP")
                    $0.update(\.endpoint, to: "https://fail-mcp.invalid/mcp")
                    $0.update(\.header, to: #"{"Authorization":"Bearer cannot-save-hdr"}"#)
                    $0.update(\.isEnabled, to: false)
                }
                await MCPService.shared.waitForPendingMCPWrites()
                backend.forcedWriteError = nil

                #expect(MCPService.shared.mcpSecretStatus(for: failMCP.id) == .saveFailed)
                let mcpSaveFailedMsg = try #require(MCPService.shared.missingSecretMessage(forServer: failMCP.id))
                #expect(mcpSaveFailedMsg == String(localized: "Please re-enter the headers."))
                #expect(mcpSaveFailedMsg != String(localized: "Please re-enter the API key."))
                #expect(!mcpSaveFailedMsg.contains(" · "))

                // Low 1: Case-mismatched delete cleans Keychain for BOTH matched file case AND caller ID.
                let ts = Date(timeIntervalSince1970: 1_736_300_000)
                let mixedModelId = "MiXeD-Model-ID"
                let lowerModelId = mixedModelId.lowercased()
                let mixedMCPId = "MiXeD-MCP-ID"
                let lowerMCPId = mixedMCPId.lowercased()

                try SmallFileStore.save(CloudModelFile(
                    objectId: mixedModelId, deviceId: "dev", model_identifier: "case/m",
                    model_list_endpoint: "", creation: ts, modified: ts,
                    endpoint: "https://case.invalid", modifiedMs: 1_736_300_000_000, hasSecret: true,
                ), in: area)
                try SmallFileStore.save(MCPServerFile(
                    objectId: mixedMCPId, deviceId: "dev", name: "Case MCP",
                    endpoint: "https://case-mcp.invalid/mcp",
                    creation: ts, modified: ts, modifiedMs: 1_736_300_000_000, hasSecret: true,
                ), in: area)

                try secretStore.writeModelSecret(ModelSecret(token: "orig-case-model", headers: [:]), for: mixedModelId)
                try secretStore.writeModelSecret(ModelSecret(token: "lower-case-model", headers: [:]), for: lowerModelId)
                try secretStore.writeMCPHeader("Bearer orig-case-mcp", for: mixedMCPId)
                try secretStore.writeMCPHeader("Bearer lower-case-mcp", for: lowerMCPId)

                try SmallFileStore.delete(id: lowerModelId, kind: .model, in: area, secretStore: secretStore)
                try SmallFileStore.delete(id: lowerMCPId, kind: .mcp, in: area, secretStore: secretStore)

                #expect(secretStore.readModelSecret(for: mixedModelId) == nil, "original-case model Keychain entry deleted")
                #expect(secretStore.readModelSecret(for: lowerModelId) == nil, "caller-case model Keychain entry deleted")
                #expect(secretStore.readMCPHeader(for: mixedMCPId) == nil, "original-case MCP Keychain entry deleted")
                #expect(secretStore.readMCPHeader(for: lowerMCPId) == nil, "caller-case MCP Keychain entry deleted")
            } catch {
                await cleanupRB()
                throw error
            }
            await cleanupRB()
        }
    }
}
