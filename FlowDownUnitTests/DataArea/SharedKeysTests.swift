import Combine
@preconcurrency @testable import FlowDown
import Foundation
import os
@testable import Storage
import Testing

/// API keys and tool server headers in the iCloud Keychain. The ones named `control, …` run the same steps without the trigger.
@Suite(.serialized, .globalAppState)
struct SharedKeysTests {
    typealias F = DataAreaFixtures
    typealias Sandbox = DataAreaSandbox

    private static let sharedHeader = #"{"Authorization":"Bearer shared-header"}"#

    // MARK: Deleting With Sync Off

    @Test @MainActor
    func `deleting a model with iCloud sync off keeps its key for the other devices`() async throws {
        try await SyncedDevice.with("delete-model") { device in
            let shared = try await Self.shareThenTurnSyncOff(device)
            ModelManager.shared.removeCloudModel(identifier: shared.modelId)
            await SmallFilesCoordinator.shared.waitForPendingWrites()

            #expect(F.exists(shared.modelFileInICloud), "the model itself is still there for the other devices")
            let key = device.modelKeyInICloudKeychain(shared.modelId)
            #expect(key == "shared-key", "key the other devices have: \(key ?? "nil")")
        }
    }

    @Test @MainActor
    func `deleting a tool server with iCloud sync off keeps its header for the other devices`() async throws {
        try await SyncedDevice.with("delete-server") { device in
            let shared = try await Self.shareThenTurnSyncOff(device)
            MCPService.shared.remove(shared.serverId)
            await SmallFilesCoordinator.shared.waitForPendingWrites()

            #expect(F.exists(shared.serverFileInICloud), "the server itself is still there for the other devices")
            let header = device.headerInICloudKeychain(shared.serverId)
            #expect(header == Self.sharedHeader, "header the other devices have: \(header ?? "nil")")
        }
    }

    @Test @MainActor
    func `control, turning iCloud sync off without deleting keeps key and header for the other devices`() async throws {
        try await SyncedDevice.with("delete-control") { device in
            let shared = try await Self.shareThenTurnSyncOff(device)
            await SmallFilesCoordinator.shared.waitForPendingWrites()
            #expect(device.modelKeyInICloudKeychain(shared.modelId) == "shared-key")
            #expect(device.headerInICloudKeychain(shared.serverId) == Self.sharedHeader)
        }
    }

    @Test @MainActor
    func `turning iCloud sync on again deletes the key and header of what was deleted meanwhile`() async throws {
        try await SyncedDevice.with("delete-then-sync") { device in
            let shared = try await Self.shareThenTurnSyncOff(device)
            ModelManager.shared.removeCloudModel(identifier: shared.modelId)
            MCPService.shared.remove(shared.serverId)
            await SmallFilesCoordinator.shared.waitForPendingWrites()
            try #require(device.modelKeyInICloudKeychain(shared.modelId) == "shared-key")
            try #require(device.headerInICloudKeychain(shared.serverId) == Self.sharedHeader)

            let iCloud = try await device.setSync(true)
            try #require(iCloud.kind == .iCloud)
            #expect(SmallFileStore.hasDeletionMarker(id: shared.modelId, kind: .model, in: iCloud))
            #expect(SmallFileStore.hasDeletionMarker(id: shared.serverId, kind: .mcp, in: iCloud))
            #expect(device.modelKeyInICloudKeychain(shared.modelId) == nil)
            #expect(device.headerInICloudKeychain(shared.serverId) == nil)
        }
    }

    @Test @MainActor
    func `deleting a model that was never in iCloud deletes its key everywhere`() async throws {
        try await SyncedDevice.with("delete-local") { device in
            _ = try await Self.shareThenTurnSyncOff(device)
            let model = CloudModel(
                deviceId: "device-b", model_identifier: "local/only", endpoint: "https://api.example.invalid/v1/chat/completions",
                token: "local-key",
            )
            ModelManager.shared.insertCloudModel(model)
            await SmallFilesCoordinator.shared.waitForPendingWrites()
            try #require(device.secretStore.readModelSecret(for: model.id)?.token == "local-key")
            ModelManager.shared.removeCloudModel(identifier: model.id)
            await SmallFilesCoordinator.shared.waitForPendingWrites()
            #expect(device.secretStore.readModelSecret(for: model.id) == nil)
        }
    }

    @Test @MainActor
    func `deleting in Files with iCloud sync off keeps key and header for the other devices`() async throws {
        try await SyncedDevice.with("delete-files") { device in
            let shared = try await Self.shareThenTurnSyncOff(device)
            let area = try #require(SmallFilesCoordinator.shared.activeArea)
            let store = device.secretStore
            try await DataAreaQueue.shared.perform {
                // What a request from the File Provider ends up in; its ids are lowercase.
                try SmallFileStore.delete(id: shared.modelId.lowercased(), kind: .model, in: area, secretStore: store)
                try SmallFileStore.delete(id: shared.serverId.lowercased(), kind: .mcp, in: area, secretStore: store)
            }
            #expect(device.modelKeyInICloudKeychain(shared.modelId) == "shared-key")
            #expect(device.headerInICloudKeychain(shared.serverId) == Self.sharedHeader)
        }
    }

    private struct Shared {
        var modelId: String
        var serverId: String
        var modelFileInICloud: URL
        var serverFileInICloud: URL
    }

    /// A model and a tool server in iCloud, then sync is turned off on this device.
    @MainActor
    private static func shareThenTurnSyncOff(_ device: SyncedDevice) async throws -> Shared {
        let iCloud = try await device.open()
        try #require(iCloud.kind == .iCloud)
        let model = CloudModel(
            deviceId: "device-b", model_identifier: "audit/shared", endpoint: "https://api.example.invalid/v1/chat/completions",
            token: "shared-key", name: "Shared Model",
        )
        ModelManager.shared.insertCloudModel(model)
        let server = MCPService.shared.create {
            $0.update(\.name, to: "Shared Server")
            $0.update(\.endpoint, to: "https://mcp.example.invalid/mcp")
            $0.update(\.header, to: Self.sharedHeader)
            $0.update(\.isEnabled, to: false)
        }
        await SmallFilesCoordinator.shared.waitForPendingWrites()
        try #require(device.modelKeyInICloudKeychain(model.id) == "shared-key")
        try #require(device.headerInICloudKeychain(server.id) == Self.sharedHeader)

        let local = try await device.setSync(false)
        try #require(local.kind == .local)
        try #require(ModelManager.shared.cloudModel(identifier: model.id)?.token == "shared-key")
        try #require(MCPService.shared.server(with: server.id)?.header == Self.sharedHeader)
        return Shared(
            modelId: model.id, serverId: server.id,
            modelFileInICloud: SmallFileKind.model.fileURL(in: iCloud, id: model.id),
            serverFileInICloud: SmallFileKind.mcp.fileURL(in: iCloud, id: server.id),
        )
    }

    // MARK: Upgrading A Second Device

    private static let newHeader = #"{"Authorization":"Bearer new-header"}"#

    @Test
    func `updating a second device from 5.x keeps the API key and header changed on the first one`() async throws {
        let result = try await Self.upgradeSecondDevice("upgrade", newerFilesAreListed: false)
        #expect(result.key == "new-key", "API key on all devices: \(result.key ?? "nil")")
        #expect(result.header == Self.newHeader, "header on all devices: \(result.header ?? "nil")")
        #expect(result.keyLater == "new-key", "API key after the newer model file arrived: \(result.keyLater ?? "nil")")
        #expect(result.headerLater == Self.newHeader, "header after the newer server file arrived: \(result.headerLater ?? "nil")")
    }

    @Test
    func `control, a second device that already has the first one's files keeps the new key and header`() async throws {
        let result = try await Self.upgradeSecondDevice("upgrade-control", newerFilesAreListed: true)
        #expect(result.key == "new-key")
        #expect(result.header == Self.newHeader)
        #expect(result.keyLater == "new-key")
        #expect(result.headerLater == Self.newHeader)
    }

    @Test @MainActor
    func `starting the updated app on a second device keeps the API key changed on the first one`() async throws {
        let result = try await Self.startUpdatedApp("upgrade-launch", newerFilesAreListed: false)
        #expect(result.key == "new-key", "API key the app uses: \(result.key ?? "nil")")
        #expect(result.keyLater == "new-key", "API key in the iCloud Keychain: \(result.keyLater ?? "nil")")
        #expect(result.header == Self.newHeader, "header the app uses: \(result.header ?? "nil")")
        #expect(result.headerLater == Self.newHeader, "header in the iCloud Keychain: \(result.headerLater ?? "nil")")
    }

    @Test @MainActor
    func `control, starting the updated app on a second device that has the first one's files keeps the new key`() async throws {
        let result = try await Self.startUpdatedApp("upgrade-launch-control", newerFilesAreListed: true)
        #expect(result.key == "new-key", "API key the app uses: \(result.key ?? "nil")")
        #expect(result.keyLater == "new-key", "API key in the iCloud Keychain: \(result.keyLater ?? "nil")")
        #expect(result.header == Self.newHeader, "header the app uses: \(result.header ?? "nil")")
        #expect(result.headerLater == Self.newHeader, "header in the iCloud Keychain: \(result.headerLater ?? "nil")")
    }

    /// The whole start of the app; the old model and server are also in the 5.x iCloud history. `key` and `header` are what the
    /// app uses, `keyLater` and `headerLater` what is in the iCloud Keychain.
    @MainActor
    private static func startUpdatedApp(_ label: String, newerFilesAreListed: Bool) async throws -> UpgradeResult {
        struct History: LegacyCloudKitPulling {
            func pull(sinceChangeToken _: Data?, force _: Bool, timeout _: TimeInterval) async -> LegacyCloudKitPullResult {
                var delta = LegacyPullDelta()
                delta.cloudModels = [LegacyCloudModelRow(OldAppData.model())]
                delta.mcpServers = [LegacyMCPServerRow(OldAppData.server())]
                return .completed(delta)
            }
        }
        var result = UpgradeResult()
        try await SyncedDevice.with(label, puller: History(), oldDatabase: OldAppData.seed) { device in
            try device.secretStore.writeModelSecret(ModelSecret(token: "new-key", headers: [:]), for: OldAppData.modelId)
            try device.secretStore.writeMCPHeader(Self.newHeader, for: OldAppData.serverId)
            if newerFilesAreListed {
                let sandbox = device.sandbox
                try deliverNewerFiles(to: sandbox.setup(sandbox.environment(iCloud: true, syncEnabled: true)).area)
            }
            let area = try await device.launch()
            try #require(area.kind == .iCloud)
            try #require(device.conversationIds(in: area) == OldAppData.chatIds)
            result = UpgradeResult(
                key: ModelManager.shared.cloudModel(identifier: OldAppData.modelId)?.token,
                header: MCPService.shared.server(with: OldAppData.serverId)?.header,
                keyLater: device.modelKeyInICloudKeychain(OldAppData.modelId),
                headerLater: device.headerInICloudKeychain(OldAppData.serverId),
            )
        }
        return result
    }

    private struct UpgradeResult {
        var key, header, keyLater, headerLater: String?
    }

    /// The first device changed key and header after its update; both are in the iCloud Keychain. The second device has the
    /// 5.x database with the old ones. `newerFilesAreListed`: iCloud Drive has already delivered the first device's files.
    private static func upgradeSecondDevice(_ label: String, newerFilesAreListed: Bool) async throws -> UpgradeResult {
        let sandbox = try Sandbox(label)
        defer { sandbox.finish() }
        let databaseDir = sandbox.folder.appendingPathComponent("Objects.db", isDirectory: true)
        let seeder = try SQLiteTestSeeder(databaseDir: databaseDir)
        try OldAppData.seedKeysOnly(seeder)
        try seeder.checkpointAndClose()
        let reader = LegacySQLiteReader(databaseDir: databaseDir)
        defer { reader.close() }
        let area = try sandbox.setup(sandbox.environment(iCloud: true, syncEnabled: true)).area
        let secretStore = SecretStore(backend: FakeKeychainBackend())
        try secretStore.writeModelSecret(ModelSecret(token: "new-key", headers: [:]), for: OldAppData.modelId)
        try secretStore.writeMCPHeader(Self.newHeader, for: OldAppData.serverId)

        if newerFilesAreListed { try deliverNewerFiles(to: area) }

        var result = UpgradeResult()
        func migrate() async throws -> MigrationRunResult {
            try await DataAreaMigrationOrchestrator(
                legacyReader: reader, area: area, migrationStateURL: MigrationStateStore.fileURL(for: area), secretStore: secretStore,
                cloudPuller: NoHistory(),
            ).runPhase1SmallFilesOnly()
        }
        let first = try await migrate()
        try #require(first.state.smallFilesCompleted && first.state.failedItems.isEmpty)
        result.key = secretStore.readModelSecret(for: OldAppData.modelId)?.token
        result.header = secretStore.readMCPHeader(for: OldAppData.serverId)

        try deliverNewerFiles(to: area)
        _ = try await migrate()
        try #require(SmallFileStore.loadOne(CloudModelFile.self, id: OldAppData.modelId, in: area)?.name == "Changed on the first device")
        result.keyLater = secretStore.readModelSecret(for: OldAppData.modelId)?.token
        result.headerLater = secretStore.readMCPHeader(for: OldAppData.serverId)
        return result
    }

    /// The first device's files: changed a day after the 5.x data, their secrets only in the Keychain.
    private static func deliverNewerFiles(to area: any DataArea) throws {
        let newer = OldAppData.date.addingTimeInterval(86400)
        let newerMs = ConversationTimestamp.milliseconds(of: newer)
        let model = OldAppData.model()
        model.update(\.name, to: "Changed on the first device")
        model.markModified(newer)
        let modelFile = CloudModelFile(cloudModel: model, modifiedMs: newerMs, hasSecret: true, stripSecrets: true)
        let server = OldAppData.server()
        server.update(\.name, to: "Changed on the first device")
        server.markModified(newer)
        let serverFile = MCPServerFile(server: server, modifiedMs: newerMs, hasSecret: true, stripSecrets: true)
        try DataAreaFiles.writeSmallFile(modelFile.encode(), to: SmallFileKind.model.fileURL(in: area, id: OldAppData.modelId))
        try DataAreaFiles.writeSmallFile(serverFile.encode(), to: SmallFileKind.mcp.fileURL(in: area, id: OldAppData.serverId))
    }

    @Test(arguments: [false, true])
    func `updating from 5.x deletes the key and header of deleted items everywhere only with iCloud sync on`(syncEnabled: Bool) async throws {
        let sandbox = try Sandbox("upgrade-removed")
        defer { sandbox.finish() }
        let databaseDir = sandbox.folder.appendingPathComponent("Objects.db", isDirectory: true)
        let seeder = try SQLiteTestSeeder(databaseDir: databaseDir)
        let model = OldAppData.model()
        model.update(\.removed, to: true)
        try seeder.insert(model)
        let server = OldAppData.server()
        server.update(\.removed, to: true)
        try seeder.insert(server)
        try seeder.checkpointAndClose()
        let reader = LegacySQLiteReader(databaseDir: databaseDir)
        defer { reader.close() }
        let area = try sandbox.setup(sandbox.environment(iCloud: true, syncEnabled: syncEnabled)).area
        try #require(area.kind == (syncEnabled ? .iCloud : .local))
        let keychain = FakeKeychainBackend()
        let secretStore = SecretStore(backend: keychain)
        try secretStore.writeModelSecret(ModelSecret(token: "shared-key", headers: [:]), for: OldAppData.modelId)
        try secretStore.writeMCPHeader(Self.sharedHeader, for: OldAppData.serverId)
        let entries = [(SecretStore.modelSecretService, OldAppData.modelId), (SecretStore.mcpHeaderService, OldAppData.serverId)]
        for (service, account) in entries {
            keychain.setRaw(Data("{}".utf8), service: service, account: account, synchronizable: false)
        }

        let run = try await DataAreaMigrationOrchestrator(
            legacyReader: reader, area: area, migrationStateURL: MigrationStateStore.fileURL(for: area), secretStore: secretStore,
            cloudPuller: NoHistory(),
        ).runPhase1SmallFilesOnly()
        try #require(run.state.smallFilesCompleted && run.state.failedItems.isEmpty)
        #expect(SmallFileStore.hasDeletionMarker(id: OldAppData.modelId, kind: .model, in: area))
        #expect(SmallFileStore.hasDeletionMarker(id: OldAppData.serverId, kind: .mcp, in: area))
        for (service, account) in entries {
            #expect((keychain.storedItem(service: service, account: account, synchronizable: true) == nil) == syncEnabled, "\(service)")
            #expect(keychain.storedItem(service: service, account: account, synchronizable: false) == nil, "\(service)")
        }
    }

    private struct NoHistory: LegacyCloudKitPulling {
        func pull(sinceChangeToken _: Data?, force _: Bool, timeout _: TimeInterval) async -> LegacyCloudKitPullResult { .skipped }
    }

    // MARK: Renaming

    @Test @MainActor
    func `renaming a model does not write its API key again`() async throws {
        try await SyncedDevice.with("rename") { device in
            try await device.open()
            let modelId = await Self.insertModel(key: "my-key")
            let before = device.keychain.writeCount
            try #require(before > 0)
            await Self.rename(modelId)
            let writes = device.keychain.writeCount - before
            #expect(writes == 0, "Keychain writes for a rename: \(writes)")
            #expect(device.modelKeyInICloudKeychain(modelId) == "my-key")
        }
    }

    @Test @MainActor
    func `control, renaming a tool server does not write its header again`() async throws {
        try await SyncedDevice.with("rename-control") { device in
            try await device.open()
            let server = MCPService.shared.create {
                $0.update(\.name, to: "Before")
                $0.update(\.endpoint, to: "https://mcp.example.invalid/mcp")
                $0.update(\.header, to: Self.sharedHeader)
                $0.update(\.isEnabled, to: false)
            }
            await SmallFilesCoordinator.shared.waitForPendingWrites()
            let before = device.keychain.writeCount
            try #require(before > 0)
            MCPService.shared.edit(identifier: server.id) { $0.update(\.name, to: "After") }
            await SmallFilesCoordinator.shared.waitForPendingWrites()
            #expect(MCPService.shared.server(with: server.id)?.name == "After")
            #expect(device.keychain.writeCount - before == 0)
        }
    }

    @Test @MainActor
    func `renaming a model while a new key from another device is on its way keeps the new key`() async throws {
        let key = try await Self.renameWhileNewKeyIsOnItsWay("rename-late", arrivesBeforeRename: false)
        #expect(key == "new-key", "key on all devices after the rename: \(key ?? "nil")")
    }

    @Test @MainActor
    func `control, renaming a model after the new key arrived keeps the new key`() async throws {
        let key = try await Self.renameWhileNewKeyIsOnItsWay("rename-late-control", arrivesBeforeRename: true)
        #expect(key == "new-key")
    }

    @MainActor
    private static func insertModel(key: String) async -> String {
        let model = CloudModel(
            deviceId: "device-b", model_identifier: "audit/rename", endpoint: "https://api.example.invalid/v1/chat/completions",
            token: key, name: "Before",
        )
        ModelManager.shared.insertCloudModel(model)
        await SmallFilesCoordinator.shared.waitForPendingWrites()
        return model.id
    }

    @MainActor
    private static func rename(_ modelId: String) async {
        ModelManager.shared.editCloudModel(identifier: modelId) { $0.update(\.name, to: "After") }
        await SmallFilesCoordinator.shared.waitForPendingWrites()
        #expect(ModelManager.shared.cloudModel(identifier: modelId)?.name == "After")
    }

    @MainActor
    private static func renameWhileNewKeyIsOnItsWay(_ label: String, arrivesBeforeRename: Bool) async throws -> String? {
        let keychain = LateKeychain()
        var result: String?
        try await SyncedDevice.with(label, keychain: keychain) { device in
            try await device.open()
            let modelId = await insertModel(key: "old-key")
            try keychain.changeOnAnotherDevice {
                try SecretStore(backend: $0).writeModelSecret(ModelSecret(token: "new-key", headers: [:]), for: modelId)
            }
            if arrivesBeforeRename { keychain.deliver() }
            try #require(device.secretStore.readModelSecret(for: modelId)?.token == (arrivesBeforeRename ? "new-key" : "old-key"))
            await rename(modelId)
            keychain.deliver()
            result = device.secretStore.readModelSecret(for: modelId)?.token
        }
        return result
    }

    /// The iCloud Keychain on a device that has not got the latest change yet: reads see what has arrived, a write is the
    /// latest one everywhere.
    private final class LateKeychain: KeychainBackend, @unchecked Sendable {
        private struct Key: Hashable {
            var service, account: String
            var synchronizable: Bool
        }

        private let state = OSAllocatedUnfairLock(initialState: (here: [Key: Data](), everywhere: [Key: Data]()))

        func deliver() { state.withLock { $0.here = $0.everywhere } }

        func changeOnAnotherDevice(_ change: (any KeychainBackend) throws -> Void) rethrows {
            let other = LateKeychain()
            other.state.withLock { [everywhere = state.withLock { $0.everywhere }] in $0 = (everywhere, everywhere) }
            try change(other)
            let latest = other.state.withLock { $0.everywhere }
            state.withLock { $0.everywhere = latest }
        }

        func read(service: String, account: String, synchronizable: Bool) -> Result<Data?, KeychainError> {
            .success(state.withLock { $0.here[Key(service: service, account: account, synchronizable: synchronizable)] })
        }

        func write(_ data: Data, service: String, account: String, synchronizable: Bool, accessible _: String) -> Result<Void, KeychainError> {
            let key = Key(service: service, account: account, synchronizable: synchronizable)
            state.withLock {
                $0.here[key] = data
                $0.everywhere[key] = data
            }
            return .success(())
        }

        func delete(service: String, account: String, synchronizable: Bool) -> Result<Void, KeychainError> {
            let key = Key(service: service, account: account, synchronizable: synchronizable)
            state.withLock {
                $0.here[key] = nil
                $0.everywhere[key] = nil
            }
            return .success(())
        }

        func deleteAll(service: String, synchronizable: Bool) -> Result<Void, KeychainError> {
            state.withLock {
                $0.here = $0.here.filter { $0.key.service != service || $0.key.synchronizable != synchronizable }
                $0.everywhere = $0.everywhere.filter { $0.key.service != service || $0.key.synchronizable != synchronizable }
            }
            return .success(())
        }
    }
}
