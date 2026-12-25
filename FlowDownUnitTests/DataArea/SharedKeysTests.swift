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
        // Until the files of the first one are here, the second one goes on with its own.
        #expect(result.key == "old-key", "API key the app uses: \(result.key ?? "nil")")
        #expect(result.keyLater == "new-key", "API key in the iCloud Keychain: \(result.keyLater ?? "nil")")
        #expect(result.header == OldAppData.header, "header the app uses: \(result.header ?? "nil")")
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
    private static func deliverNewerFiles(
        to area: any DataArea, after: TimeInterval = 86400, server address: String? = nil, hasSecret: Bool = true,
    ) throws {
        let newer = OldAppData.date.addingTimeInterval(after)
        let newerMs = ConversationTimestamp.milliseconds(of: newer)
        let model = OldAppData.model()
        model.update(\.name, to: "Changed on the first device")
        if let address { model.update(\.endpoint, to: address) }
        model.markModified(newer)
        let modelFile = CloudModelFile(cloudModel: model, modifiedMs: newerMs, hasSecret: hasSecret, stripSecrets: true)
        let server = OldAppData.server()
        server.update(\.name, to: "Changed on the first device")
        if let address { server.update(\.endpoint, to: address) }
        server.markModified(newer)
        let serverFile = MCPServerFile(server: server, modifiedMs: newerMs, hasSecret: hasSecret, stripSecrets: true)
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

    /// The old iCloud history has the model and the server with another name, given a day later in 5.x. Their key and header are the
    /// old ones.
    private struct RenamedLater: LegacyCloudKitPulling {
        func pull(sinceChangeToken _: Data?, force _: Bool, timeout _: TimeInterval) async -> LegacyCloudKitPullResult {
            let later = OldAppData.date.addingTimeInterval(86400), model = OldAppData.model(), server = OldAppData.server()
            model.update(\.name, to: "Renamed in 5.x")
            model.markModified(later)
            server.update(\.name, to: "Renamed in 5.x")
            server.markModified(later)
            var delta = LegacyPullDelta()
            delta.cloudModels = [LegacyCloudModelRow(model)]
            delta.mcpServers = [LegacyMCPServerRow(server)]
            return .completed(delta)
        }
    }

    // MARK: The Other Device Updated Earlier

    /// This device still has the 5.x data with "old-key" and `OldAppData.header`; the other one has 6.0 already.
    private struct LaterDevice {
        var area: any DataArea
        var keychain: FakeKeychainBackend
        var reader: LegacySQLiteReader
        var secretStore: SecretStore { SecretStore(backend: keychain) }

        static func with(_ label: String, isSynced: Bool = true, _ body: (LaterDevice) async throws -> Void) async throws {
            let sandbox = try Sandbox(label)
            defer { sandbox.finish() }
            let databaseDir = sandbox.folder.appendingPathComponent("Objects.db", isDirectory: true)
            let seeder = try SQLiteTestSeeder(databaseDir: databaseDir)
            try OldAppData.seedKeysOnly(seeder)
            try seeder.checkpointAndClose()
            let reader = LegacySQLiteReader(databaseDir: databaseDir)
            defer { reader.close() }
            let area = try sandbox.setup(sandbox.environment(iCloud: true, syncEnabled: isSynced)).area
            try await body(LaterDevice(area: area, keychain: FakeKeychainBackend(), reader: reader))
        }

        func orchestrator(history: any LegacyCloudKitPulling = NoHistory()) -> DataAreaMigrationOrchestrator {
            DataAreaMigrationOrchestrator(
                legacyReader: reader, area: area, migrationStateURL: MigrationStateStore.fileURL(for: area), secretStore: secretStore,
                cloudPuller: history,
            )
        }

        @discardableResult
        func migrate() async throws -> MigrationRunResult {
            let result = try await orchestrator().runPhase1SmallFilesOnly()
            #expect(result.state.smallFilesCompleted)
            #expect(result.state.failedItems.isEmpty)
            #expect(LocalSecretFailures.all(in: LocalSecretFailures.fileURL(for: area)).isEmpty)
            return result
        }

        /// Key and header, in the iCloud Keychain or for this device only.
        func kept(inICloud: Bool) throws -> [String?] {
            func data(_ service: String, _ id: String) -> Data? {
                keychain.storedItem(service: service, account: id, synchronizable: inICloud)?.data
            }
            return try [
                data(SecretStore.modelSecretService, OldAppData.modelId).map { try JSONDecoder().decode(ModelSecret.self, from: $0).token },
                data(SecretStore.mcpHeaderService, OldAppData.serverId).map { try JSONDecoder().decode(MCPSecret.self, from: $0).header },
            ]
        }

        /// What the app sends with the files that are here.
        func used() -> [String?] {
            let token = SmallFileStore.loadOne(CloudModelFile.self, id: OldAppData.modelId, in: area)
                .map { CloudModelSecretSanitizer.restore(file: $0, secret: secretStore.readModelSecret(for: $0)).model.token }
            return [
                token?.isEmpty == true ? nil : token,
                SmallFileStore.loadOne(MCPServerFile.self, id: OldAppData.serverId, in: area).flatMap { secretStore.readMCPHeader(for: $0) },
            ]
        }

        /// Files older than the ones here: iCloud puts them in the place of these, which are conflict versions then.
        func deliverOlderFiles() throws {
            let versions = try #require(area.versions as? FakeVersionProvider)
            for file in [SmallFileKind.model.fileURL(in: area, id: OldAppData.modelId), SmallFileKind.mcp.fileURL(in: area, id: OldAppData.serverId)] {
                let here = area.rootURL.deletingLastPathComponent().appendingPathComponent("here-\(file.lastPathComponent)")
                try Data(contentsOf: file).write(to: here)
                versions.add(DataAreaConflictVersion(id: "here", url: here, modificationDate: nil, savingComputer: nil), of: file)
            }
            try SharedKeysTests.deliverNewerFiles(to: area, after: -86400)
        }

        /// As 6.0.1 left it, which did not keep what was another one than in iCloud Keychain.
        func dropOwn() throws {
            try secretStore.deleteLocalFallbackModelSecret(for: OldAppData.modelId)
            try secretStore.deleteLocalFallbackMCPHeader(for: OldAppData.serverId)
        }
    }

    private static let oldKeys: [String?] = ["old-key", OldAppData.header]
    private static let newKeys: [String?] = ["new-key", newHeader]
    private static let noKeys: [String?] = [nil, nil]

    /// The iCloud Keychain brings the other device's key and header; what is kept for this device only stays.
    private static func deliverNewKeys(to keychain: FakeKeychainBackend, server: String? = nil) throws {
        try deliver(newKeys, to: keychain, server: server)
    }

    private static func deliver(
        _ keys: [String?], headers: [String: String] = [:], to keychain: FakeKeychainBackend, server: String? = nil,
    ) throws {
        let other = FakeKeychainBackend(), store = SecretStore(backend: other)
        try store.writeModelSecret(ModelSecret(token: keys[0] ?? "", headers: headers, boundEndpointOrigin: server), for: OldAppData.modelId)
        try store.writeMCPHeader(keys[1], for: OldAppData.serverId)
        for (service, id) in [(SecretStore.modelSecretService, OldAppData.modelId), (SecretStore.mcpHeaderService, OldAppData.serverId)] {
            let item = try #require(other.storedItem(service: service, account: id, synchronizable: true))
            keychain.setRaw(item.data, service: service, account: id, synchronizable: true)
        }
    }

    @Test(arguments: [true, false])
    func `newer files that come without key and header leave this device its own, until the others arrive`(isSameServer: Bool) async throws {
        try await LaterDevice.with("later-no-key-\(isSameServer)") { device in
            try Self.deliverNewerFiles(to: device.area, server: isSameServer ? nil : "https://other.example.invalid/v1")
            try await device.migrate()
            #expect(try device.kept(inICloud: true) == Self.noKeys, "it may be older than the one of the other device")
            // A key is not for another server.
            #expect(try device.kept(inICloud: false) == (isSameServer ? Self.oldKeys : Self.noKeys))
            #expect(device.used() == (isSameServer ? Self.oldKeys : Self.noKeys))
            try #require(SmallFileStore.loadOne(CloudModelFile.self, id: OldAppData.modelId, in: device.area)?.name == "Changed on the first device")

            try Self.deliverNewKeys(to: device.keychain)
            #expect(device.used() == Self.newKeys)
        }
    }

    @Test(arguments: [true, false])
    func `with another key and header in the iCloud Keychain this device goes on with its own, until newer files arrive`(isSynced: Bool) async throws {
        try await LaterDevice.with("later-differs-\(isSynced)", isSynced: isSynced) { device in
            try #require(device.area.kind == (isSynced ? .iCloud : .local))
            try Self.deliverNewKeys(to: device.keychain)
            for _ in 1 ... 2 {
                try await device.migrate()
                #expect(device.used() == Self.oldKeys)
                #expect(try device.kept(inICloud: true) == Self.newKeys)
                #expect(try device.kept(inICloud: false) == Self.oldKeys)
            }
            try device.deliverOlderFiles()
            #expect(device.used() == Self.oldKeys, "an older version")
            try Self.deliverNewerFiles(to: device.area)
            #expect(device.used() == Self.newKeys)
            #expect(try device.kept(inICloud: true) == Self.newKeys)
        }
    }

    @Test(arguments: [TimeInterval(0), -86400])
    func `files of the other device that are here before its key and header do not make the old ones those of all devices`(after: TimeInterval) async throws {
        try await LaterDevice.with("files-first\(after)") { device in
            try Self.deliverNewerFiles(to: device.area, after: after)
            try await device.migrate()
            #expect(try device.kept(inICloud: true) == Self.noKeys)
            #expect(device.used() == Self.oldKeys)
            try Self.deliverNewKeys(to: device.keychain)
            #expect(device.used() == Self.newKeys)
        }
    }

    enum BeforeTheRename: CaseIterable, Sendable { case notUpdated, usesTheSharedKey, usesItsOwn }

    @Test(arguments: BeforeTheRename.allCases)
    func `a model and server renamed in 5 x since do not bring the old key and header to any device`(_ before: BeforeTheRename) async throws {
        try await LaterDevice.with("renamed-in-5x-\(before)") { device in
            switch before {
            case .notUpdated:
                // The other device entered its key before the last change here, and its files are here already.
                try Self.deliverNewerFiles(to: device.area, after: -86400)
                try Self.deliverNewKeys(to: device.keychain)
                try await device.migrate()
            case .usesTheSharedKey:
                try await device.migrate()
                try Self.deliverNewKeys(to: device.keychain)
            case .usesItsOwn:
                try Self.deliverNewKeys(to: device.keychain)
                try await device.migrate()
            }
            if before != .notUpdated {
                let run = try await device.orchestrator(history: RenamedLater()).run(configuration: .init(forceLegacyCloudPull: true))
                #expect(run.state.failedItems.isEmpty)
                try #require(SmallFileStore.loadOne(CloudModelFile.self, id: OldAppData.modelId, in: device.area)?.name == "Renamed in 5.x")
                try #require(SmallFileStore.loadOne(MCPServerFile.self, id: OldAppData.serverId, in: device.area)?.name == "Renamed in 5.x")
            }
            #expect(try device.kept(inICloud: true) == Self.newKeys)
            // A device goes on with what it used.
            #expect(device.used() == (before == .usesTheSharedKey ? Self.newKeys : Self.oldKeys))
            #expect(try device.kept(inICloud: false) == (before == .usesTheSharedKey ? Self.noKeys : Self.oldKeys))
        }
    }

    @Test
    func `the key and header in use stay when the old data is gone through again for another folder`() async throws {
        try await LaterDevice.with("another-folder") { device in
            // What this device made of the same old data, with the key and header entered since.
            try Self.deliverNewerFiles(to: device.area, after: 0)
            try Self.deliverNewKeys(to: device.keychain)
            try await device.migrate()
            #expect(device.used() == Self.newKeys)
            #expect(try device.kept(inICloud: true) == Self.newKeys)
            #expect(try device.kept(inICloud: false) == Self.noKeys)
        }
    }

    @Test(arguments: [true, false])
    func `another key and header in the iCloud Keychain than the ones this device was kept beside are used, also without newer files`(isSynced: Bool) async throws {
        try await LaterDevice.with("entered-since-\(isSynced)", isSynced: isSynced) { device in
            try Self.deliverNewKeys(to: device.keychain)
            try await device.migrate()
            try #require(device.used() == Self.oldKeys)
            // The same ones once more: nobody entered anything.
            try Self.deliverNewKeys(to: device.keychain, server: "https://api.example.invalid")
            #expect(device.used() == Self.oldKeys)

            let latest: [String?] = ["latest-key", Self.sharedHeader]
            try Self.deliver(latest, to: device.keychain)
            #expect(device.used() == latest)
            try await device.migrate()
            #expect(await !device.orchestrator().putBackLostSecrets())
            #expect(device.used() == latest)
            #expect(try device.kept(inICloud: true) == latest)
        }
    }

    @Test
    func `the digest of the key that was there is only in the entry of this device`() async throws {
        try await LaterDevice.with("digest") { device in
            try Self.deliverNewKeys(to: device.keychain)
            try await device.migrate()
            let own = try #require(device.secretStore.ownModelSecret(for: OldAppData.modelId))
            let ownHeader = try #require(device.secretStore.ownMCPSecret(for: OldAppData.serverId))
            let digests = try [#require(own.keptBeside), #require(ownHeader.keptBeside)]
            for service in [(SecretStore.modelSecretService, OldAppData.modelId), (SecretStore.mcpHeaderService, OldAppData.serverId)] {
                let shared = try #require(device.keychain.storedItem(service: service.0, account: service.1, synchronizable: true))
                #expect(!String(decoding: shared.data, as: UTF8.self).contains("keptBeside"))
            }
            for file in [SmallFileKind.model.fileURL(in: device.area, id: OldAppData.modelId), SmallFileKind.mcp.fileURL(in: device.area, id: OldAppData.serverId)] {
                let text = try String(decoding: Data(contentsOf: file), as: UTF8.self)
                #expect(!digests.contains { text.contains($0) })
            }
        }
    }

    @Test
    func `the same key and header in the iCloud Keychain are not kept twice`() async throws {
        try await LaterDevice.with("later-same") { device in
            let model = CloudModelSecretSanitizer.sanitize(CloudModelFile(cloudModel: OldAppData.model(), modifiedMs: 0, stripSecrets: false), isInAppEdit: true)
            try device.secretStore.writeModelSecret(#require(model.secret), for: OldAppData.modelId)
            try device.secretStore.writeMCPHeader(OldAppData.header, for: OldAppData.serverId)
            try await device.migrate()
            #expect(await !device.orchestrator().putBackLostSecrets())
            #expect(try device.kept(inICloud: true) == Self.oldKeys)
            #expect(try device.kept(inICloud: false) == Self.noKeys)
        }
    }

    enum OnTheOtherDevice: CaseIterable, Sendable { case otherServer, keyRemoved }

    @Test(arguments: OnTheOtherDevice.allCases)
    func `what only this device keeps is not used for another server, or once the key was removed`(_ change: OnTheOtherDevice) async throws {
        try await LaterDevice.with("later-\(change)") { device in
            try Self.deliverNewerFiles(to: device.area)
            try await device.migrate()
            try #require(device.used() == Self.oldKeys)
            switch change {
            case .otherServer: try Self.deliverNewerFiles(to: device.area, after: 90000, server: "https://other.example.invalid/v1")
            case .keyRemoved: try Self.deliverNewerFiles(to: device.area, after: 90000, hasSecret: false)
            }
            #expect(device.used() == Self.noKeys)
        }
    }

    @Test
    func `without iCloud Keychain the key in use is not replaced by the one in the old database`() async throws {
        try await LaterDevice.with("later-no-keychain") { device in
            device.keychain.syncEntitlementError = -34018
            try device.secretStore.writeModelSecret(ModelSecret(token: "new-key"), for: OldAppData.modelId)
            try device.secretStore.writeMCPHeader(Self.newHeader, for: OldAppData.serverId)
            try await device.migrate()
            #expect(device.used() == Self.newKeys)
            #expect(try device.kept(inICloud: false) == Self.newKeys)
        }
    }

    @Test
    func `another version of the app reads what this one keeps, and this one what others wrote`() throws {
        struct Before: Decodable { var token, header: String? }
        let keychain = FakeKeychainBackend(), store = SecretStore(backend: keychain)
        var model = CloudModelFile(cloudModel: OldAppData.model(), stripSecrets: false)
        let server = MCPServerFile(server: OldAppData.server(), stripSecrets: false)
        #expect(try store.keepModelSecretOnThisDevice(of: model) && store.keepMCPHeaderOnThisDevice(of: server))
        for (service, id) in [(SecretStore.modelSecretService, OldAppData.modelId), (SecretStore.mcpHeaderService, OldAppData.serverId)] {
            let data = try #require(keychain.storedItem(service: service, account: id, synchronizable: false)).data
            let before = try JSONDecoder().decode(Before.self, from: data)
            #expect(before.token == "old-key" || before.header == OldAppData.header)
        }

        // An entry of 6.0.1 for want of iCloud Keychain is what it was: for any version of the file.
        keychain.setRaw(Data(#"{"token":"local-key","headers":{}}"#.utf8), service: SecretStore.modelSecretService, account: OldAppData.modelId, synchronizable: false)
        keychain.setRaw(Data(#"{"header":"local-header"}"#.utf8), service: SecretStore.mcpHeaderService, account: OldAppData.serverId, synchronizable: false)
        for hasSecret in [true, false] {
            model.hasSecret = hasSecret
            #expect(store.readModelSecret(for: model)?.token == "local-key")
        }
        #expect(store.readMCPHeader(for: server) == "local-header")
        #expect(try !store.keepModelSecretBesideAnother(of: model) && !store.keepMCPHeaderBesideAnother(of: server))
        #expect(store.readModelSecret(for: OldAppData.modelId)?.token == "local-key")
    }

    @Test
    func `a key for another server stays in the iCloud Keychain, and this device uses its own`() async throws {
        try await LaterDevice.with("later-other-server") { device in
            try Self.deliverNewKeys(to: device.keychain, server: "https://other.example.invalid")
            try await device.migrate()
            #expect(device.used().first == "old-key")
            #expect(try device.kept(inICloud: true).first == "new-key")
        }
    }

    enum SinceTheUpdate: CaseIterable, Sendable { case nothing, otherServer, keyRemoved, deleted }

    @Test(arguments: SinceTheUpdate.allCases)
    func `key and header lost with 6 0 1 are back from the old database, once`(_ since: SinceTheUpdate) async throws {
        try await LaterDevice.with("lost-\(since)") { device in
            try Self.deliverNewerFiles(to: device.area)
            try await device.migrate()
            try device.secretStore.deleteModelSecret(for: OldAppData.modelId)
            try device.secretStore.deleteMCPHeader(for: OldAppData.serverId)
            switch since {
            case .nothing: break
            case .otherServer: try Self.deliverNewerFiles(to: device.area, after: 90000, server: "https://other.example.invalid/v1")
            case .keyRemoved: try Self.deliverNewerFiles(to: device.area, after: 90000, hasSecret: false)
            case .deleted:
                try SmallFileStore.delete(id: OldAppData.modelId, kind: .model, in: device.area, secretStore: device.secretStore)
                try SmallFileStore.delete(id: OldAppData.serverId, kind: .mcp, in: device.area, secretStore: device.secretStore)
            }

            #expect(await device.orchestrator().putBackLostSecrets() == (since == .nothing))
            #expect(try device.kept(inICloud: true) == Self.noKeys)
            #expect(try device.kept(inICloud: false) == (since == .nothing ? Self.oldKeys : Self.noKeys))

            try device.secretStore.deleteModelSecret(for: OldAppData.modelId)
            try device.secretStore.deleteMCPHeader(for: OldAppData.serverId)
            #expect(await !device.orchestrator().putBackLostSecrets())
            #expect(try device.kept(inICloud: false) == Self.noKeys, "what is removed later stays removed")
        }
    }

    @Test(arguments: [true, false])
    func `the key and header in use since 6 0 1 stay in use`(isSynced: Bool) async throws {
        try await LaterDevice.with("passed-over-\(isSynced)", isSynced: isSynced) { device in
            try Self.deliverNewKeys(to: device.keychain)
            try await device.migrate()
            try device.dropOwn()
            try #require(device.area.kind == (isSynced ? .iCloud : .local))
            try #require(device.used() == Self.newKeys)

            #expect(await !device.orchestrator().putBackLostSecrets())
            #expect(device.used() == Self.newKeys)
            #expect(try device.kept(inICloud: false) == Self.noKeys)
        }
    }

    @Test
    func `an old database that can never be read is not opened for lost keys at every start`() async throws {
        try await LaterDevice.with("lost-unreadable") { device in
            try await device.migrate()
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("lost-unreadable-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            // Another database: without the tables of FlowDown.
            let seeder = try SQLiteTestSeeder(databaseDir: folder)
            try seeder.checkpointAndClose()
            let file = folder.appendingPathComponent("database.db")
            try Data(repeating: 7, count: 8192).write(to: file)
            var broken = device
            broken.reader = LegacySQLiteReader(databaseDir: folder)
            defer { broken.reader.close() }
            #expect(await !broken.orchestrator().putBackLostSecrets())
            #expect(MigrationStateStore.read(from: MigrationStateStore.fileURL(for: device.area)).lookedForLostSecrets == true)
        }
    }

    @Test @MainActor
    func `starting the app puts back the key and header lost with 6 0 1`() async throws {
        try await SyncedDevice.with("lost-launch", oldDatabase: OldAppData.seed) { device in
            let sandbox = device.sandbox
            try Self.deliverNewerFiles(to: sandbox.setup(sandbox.environment(iCloud: true, syncEnabled: true)).area)
            let area = try await device.launch()
            // As 6.0.1 left it.
            try device.secretStore.deleteModelSecret(for: OldAppData.modelId)
            try device.secretStore.deleteMCPHeader(for: OldAppData.serverId)
            try MigrationStateStore.update(at: MigrationStateStore.fileURL(for: area)) { $0.lookedForLostSecrets = nil }
            await device.startAgain()
            #expect(ModelManager.shared.cloudModel(identifier: OldAppData.modelId)?.token == "old-key")
            #expect(ModelManager.shared.cloudModels.value.first { $0.id == OldAppData.modelId }?.token == "old-key")
            #expect(MCPService.shared.server(with: OldAppData.serverId)?.header == OldAppData.header)
            #expect(device.idsInICloudKeychain.isEmpty)
        }
    }

    // MARK: Editing With What Only This Device Keeps

    /// Later than an edit that the test makes now.
    private static let afterNow = Date().timeIntervalSince(OldAppData.date) + 86400

    /// The app started with the old key and header, which only this device keeps, once it was used again. `isBeside`: another
    /// device's are in iCloud Keychain and its files are not here; otherwise it is the other way round.
    @MainActor
    private static func withOwnKeys(_ label: String, isBeside: Bool, _ body: (SyncedDevice, any DataArea) async throws -> Void) async throws {
        try await SyncedDevice.with(label, oldDatabase: OldAppData.seed) { device in
            if isBeside {
                try deliverNewKeys(to: device.keychain)
            } else {
                let sandbox = device.sandbox
                try deliverNewerFiles(to: sandbox.setup(sandbox.environment(iCloud: true, syncEnabled: true)).area)
            }
            let area = try await device.launch()
            try #require(usedInApp() == oldKeys)
            try await body(device, area)
        }
    }

    @MainActor
    private static func usedInApp() -> [String?] {
        [ModelManager.shared.cloudModel(identifier: OldAppData.modelId)?.token, MCPService.shared.server(with: OldAppData.serverId)?.header]
    }

    @MainActor
    private static func edit(_ model: @escaping (inout CloudModel) -> Void, _ server: @escaping (inout ModelContextServer) -> Void) async {
        ModelManager.shared.editCloudModel(identifier: OldAppData.modelId, block: model)
        MCPService.shared.edit(identifier: OldAppData.serverId, block: server)
        await SmallFilesCoordinator.shared.waitForPendingWrites()
        await SmallFilesCoordinator.shared.reloadNow(kinds: [.model, .mcp])
    }

    @Test(arguments: [true, false]) @MainActor
    func `an edit without a new key leaves the iCloud Keychain alone, and this device goes on with its own`(isBeside: Bool) async throws {
        try await Self.withOwnKeys("own-edit-\(isBeside)", isBeside: isBeside) { device, area in
            await Self.edit { $0.update(\.name, to: "Renamed") } _: { $0.update(\.name, to: "Renamed") }
            #expect(Self.usedInApp() == Self.oldKeys)
            await Self.edit {
                $0.update(\.bodyFields, to: #"{"top_k":40}"#)
                $0.update(\.endpoint, to: "https://api.example.invalid/v2/chat/completions")
            } _: { $0.update(\.timeout, to: 77) }
            // The same header entered again.
            MCPService.shared.edit(identifier: OldAppData.serverId, updatesSecrets: true) { $0.update(\.header, to: OldAppData.header) }
            await SmallFilesCoordinator.shared.waitForPendingWrites()
            #expect(Self.usedInApp() == Self.oldKeys)
            #expect(ModelManager.shared.cloudModel(identifier: OldAppData.modelId)?.name == "Renamed")
            #expect(ModelManager.shared.cloudModel(identifier: OldAppData.modelId)?.bodyFields.contains("top_k") == true)
            #expect(!ModelManager.shared.hasEndpointOriginMismatch(forCloudModel: OldAppData.modelId))

            // The other key wins with the file it belongs to, or at once when this one was only standing in for it.
            if isBeside {
                #expect(device.modelKeyInICloudKeychain(OldAppData.modelId) == "new-key")
                #expect(device.headerInICloudKeychain(OldAppData.serverId) == Self.newHeader)
                try Self.deliverNewerFiles(to: area, after: Self.afterNow)
                await SmallFilesCoordinator.shared.reloadNow(kinds: [.model, .mcp])
            } else {
                #expect(device.idsInICloudKeychain.isEmpty)
                try Self.deliverNewKeys(to: device.keychain)
            }
            #expect(Self.usedInApp() == Self.newKeys)
        }
    }

    @Test(arguments: [true, false]) @MainActor
    func `entering another key and header replaces what only this device kept`(isBeside: Bool) async throws {
        try await Self.withOwnKeys("enter-\(isBeside)", isBeside: isBeside) { device, _ in
            await Self.edit { $0.update(\.token, to: "typed-key") } _: { $0.update(\.header, to: Self.sharedHeader) }
            #expect(Self.usedInApp() == ["typed-key", Self.sharedHeader])
            #expect(device.modelKeyInICloudKeychain(OldAppData.modelId) == "typed-key")
            #expect(device.headerInICloudKeychain(OldAppData.serverId) == Self.sharedHeader)
            #expect(device.idsInKeychain == device.idsInICloudKeychain)
        }
    }

    @Test(arguments: [true, false]) @MainActor
    func `a request header or a secret in the body added beside this device's own key does not bring that key to the others`(isBeside: Bool) async throws {
        try await Self.withOwnKeys("own-more-\(isBeside)", isBeside: isBeside) { device, area in
            func model() -> CloudModel? { ModelManager.shared.cloudModel(identifier: OldAppData.modelId) }
            ModelManager.shared.editCloudModel(identifier: OldAppData.modelId, updatesSecrets: true) { $0.update(\.headers, to: ["X-Foo": "bar"]) }
            await Self.edit { $0.update(\.bodyFields, to: #"{"api_key":"body-secret"}"#) } _: { _ in }
            #expect(model()?.token == "old-key")
            #expect(model()?.headers == ["X-Foo": "bar"])
            #expect(model()?.bodyFields.contains("body-secret") == true)
            let file = try #require(SmallFileStore.loadOne(CloudModelFile.self, id: OldAppData.modelId, in: area))
            #expect(file.hasSecret == true && file.headers.isEmpty && !file.bodyFields.contains("body-secret"))
            guard !isBeside else {
                #expect(device.secretStore.readModelSecret(for: OldAppData.modelId) == ModelSecret(token: "new-key", headers: [:]))
                try await Self.expectMissingOnAnotherDevice(OldAppData.modelId, device, key: "new-key") {
                    $0.update(\.bodyFields, to: #"{"api_key":"body-secret"}"#)
                }
                return
            }
            #expect(device.idsInICloudKeychain.isEmpty)
            // The key it stood in for is here now: what was added goes on with that one.
            try Self.deliverNewKeys(to: device.keychain)
            #expect(model()?.token == "new-key")
            #expect(model()?.headers == ["X-Foo": "bar"])
            #expect(model()?.bodyFields.contains("body-secret") == true)
        }
    }

    @Test(arguments: [true, false]) @MainActor
    func `taking away the key and header that only this device kept leaves the ones for all devices alone`(isBeside: Bool) async throws {
        try await Self.withOwnKeys("own-cleared-\(isBeside)", isBeside: isBeside) { device, area in
            let modelId = OldAppData.modelId, serverId = OldAppData.serverId
            ModelManager.shared.editCloudModel(identifier: modelId, updatesSecrets: true) { $0.update(\.token, to: "") }
            MCPService.shared.edit(identifier: serverId, updatesSecrets: true) { $0.update(\.header, to: "") }
            await SmallFilesCoordinator.shared.waitForPendingWrites()
            await SmallFilesCoordinator.shared.reloadNow(kinds: [.model, .mcp])
            #expect(device.secretStore.ownModelSecret(for: modelId)?.token == "")
            #expect(device.secretStore.ownMCPSecret(for: serverId) == nil)
            #expect(SmallFileStore.loadOne(CloudModelFile.self, id: modelId, in: area)?.hasSecret == true)
            #expect(SmallFileStore.loadOne(MCPServerFile.self, id: serverId, in: area)?.hasSecret == true)
            #expect(ModelManager.shared.cloudModelSecretStatus(for: modelId) == .available)
            if !isBeside {
                #expect(device.idsInICloudKeychain.isEmpty)
                #expect(Self.usedInApp() == ["", ""])
                try Self.deliverNewKeys(to: device.keychain)
            }
            #expect(device.modelKeyInICloudKeychain(modelId) == "new-key")
            #expect(device.headerInICloudKeychain(serverId) == Self.newHeader)
            // No key goes out from here for this model. A tool server has one entry only, and goes on with that.
            #expect(Self.usedInApp() == ["", Self.newHeader])

            // Until another one is entered on another device, or here.
            await Self.edit { $0.update(\.name, to: "Renamed") } _: { $0.update(\.name, to: "Renamed") }
            #expect(Self.usedInApp() == ["", Self.newHeader])
            try Self.deliver(["latest-key", Self.newHeader], to: device.keychain)
            #expect(Self.usedInApp() == ["latest-key", Self.newHeader])
            await Self.edit { $0.update(\.token, to: "typed-key") } _: { $0.update(\.header, to: Self.sharedHeader) }
            #expect(Self.usedInApp() == ["typed-key", Self.sharedHeader])
            #expect(device.modelKeyInICloudKeychain(modelId) == "typed-key")
            #expect(device.idsInKeychain == device.idsInICloudKeychain)
        }
    }

    @Test @MainActor
    func `a header added beside one that is this device's own key does not bring that key to the others`() async throws {
        try await SyncedDevice.with("own-header-key", oldDatabase: { seeder in
            try OldAppData.seed(seeder)
            let model = OldAppData.model()
            model.update(\.token, to: "")
            model.update(\.headers, to: ["x-api-key": "old-key"])
            try seeder.insert(model)
        }) { device in
            func headers() -> [String: String]? { ModelManager.shared.cloudModel(identifier: OldAppData.modelId)?.headers }
            func shared() -> [String: String]? { device.secretStore.readModelSecret(for: OldAppData.modelId)?.headers }
            try Self.deliver([nil, Self.newHeader], headers: ["x-api-key": "new-key"], to: device.keychain)
            _ = try await device.launch()
            try #require(headers() == ["x-api-key": "old-key"])
            ModelManager.shared.editCloudModel(identifier: OldAppData.modelId, updatesSecrets: true) {
                $0.update(\.headers, to: ["x-api-key": "old-key", "X-Foo": "bar"])
            }
            await SmallFilesCoordinator.shared.waitForPendingWrites()
            #expect(headers() == ["x-api-key": "old-key", "X-Foo": "bar"])
            #expect(shared() == ["x-api-key": "new-key"])

            // The old key does not go on inside the next one either.
            try Self.deliver([nil, Self.newHeader], headers: ["x-api-key": "newest-key"], to: device.keychain)
            #expect(headers()?["x-api-key"] == "newest-key")
        }
    }

    @Test(arguments: [true, false]) @MainActor
    func `a secret entered in the body while the question about the address is open leaves the key as it is`(isOwn: Bool) async throws {
        try await Self.withOwnKeys("asked-\(isOwn)", isBeside: true) { device, _ in
            let manager = ModelManager.shared, id = OldAppData.modelId
            if !isOwn {
                manager.editCloudModel(identifier: id, updatesSecrets: true) { $0.update(\.token, to: "typed-key") }
                await SmallFilesCoordinator.shared.waitForPendingWrites()
                var secret = try #require(device.secretStore.readModelSecret(for: id))
                secret.boundEndpointOrigin = "https://before.example.invalid"
                try device.secretStore.writeModelSecret(secret, for: id)
            } else {
                await Self.edit { $0.update(\.endpoint, to: "https://other.example.invalid/v1/chat/completions") } _: { _ in }
            }
            let mismatch = try #require(manager.endpointOriginMismatch(for: id))
            await Self.edit { $0.update(\.bodyFields, to: #"{"api_key":"body-secret"}"#) } _: { _ in }
            #expect(manager.endpointOriginMismatch(for: id) == mismatch)
            #expect(device.modelKeyInICloudKeychain(id) == (isOwn ? "new-key" : "typed-key"))
            try manager.confirmEndpointOriginChange(mismatch, for: id)
            #expect(manager.cloudModel(identifier: id)?.token == (isOwn ? "old-key" : "typed-key"))
            #expect(manager.cloudModel(identifier: id)?.bodyFields.contains("body-secret") == true)
        }
    }

    @Test @MainActor
    func `renamed here first, a key and header entered on another device are still used`() async throws {
        try await Self.withOwnKeys("own-renamed", isBeside: true) { device, _ in
            await Self.edit { $0.update(\.name, to: "Renamed") } _: { $0.update(\.name, to: "Renamed") }
            try #require(Self.usedInApp() == Self.oldKeys)
            try Self.deliver(["latest-key", Self.sharedHeader], to: device.keychain)
            #expect(Self.usedInApp() == ["latest-key", Self.sharedHeader])
            await Self.edit { $0.update(\.name, to: "Again") } _: { $0.update(\.name, to: "Again") }
            #expect(Self.usedInApp() == ["latest-key", Self.sharedHeader])
            #expect(device.modelKeyInICloudKeychain(OldAppData.modelId) == "latest-key")
            #expect(device.headerInICloudKeychain(OldAppData.serverId) == Self.sharedHeader)
        }
    }

    @Test @MainActor
    func `another server for a model asks before its own key goes there`() async throws {
        try await Self.withOwnKeys("own-address", isBeside: true) { device, _ in
            await Self.edit {
                $0.update(\.endpoint, to: "https://other.example.invalid/v1/chat/completions")
            } _: { $0.update(\.endpoint, to: "https://other.example.invalid/mcp") }
            let mismatch = try #require(ModelManager.shared.endpointOriginMismatch(for: OldAppData.modelId))
            #expect(Self.usedInApp() == ["", OldAppData.header])
            try ModelManager.shared.confirmEndpointOriginChange(mismatch, for: OldAppData.modelId)
            #expect(Self.usedInApp() == Self.oldKeys)
            #expect(device.modelKeyInICloudKeychain(OldAppData.modelId) == "new-key")
            #expect(device.headerInICloudKeychain(OldAppData.serverId) == Self.newHeader)
        }
    }

    @Test @MainActor
    func `an edit while the other device's files are not downloaded leaves its key and header alone`() async throws {
        try await SyncedDevice.with("own-not-downloaded", oldDatabase: OldAppData.seed) { device in
            let sandbox = device.sandbox
            let files = try sandbox.setup(sandbox.environment(iCloud: true, syncEnabled: true)).area
            try F.placeholder(for: SmallFileKind.model.fileURL(in: files, id: OldAppData.modelId))
            try F.placeholder(for: SmallFileKind.mcp.fileURL(in: files, id: OldAppData.serverId))
            try Self.deliverNewKeys(to: device.keychain)
            _ = try await device.launch()
            try #require(Self.usedInApp() == Self.oldKeys)
            ModelManager.shared.editCloudModel(identifier: OldAppData.modelId) { $0.update(\.name, to: "Renamed") }
            MCPService.shared.edit(identifier: OldAppData.serverId) { $0.update(\.name, to: "Renamed") }
            #expect(ModelManager.shared.cloudModel(identifier: OldAppData.modelId)?.name == "Renamed")
            #expect(Self.usedInApp() == Self.oldKeys)
            #expect(device.modelKeyInICloudKeychain(OldAppData.modelId) == "new-key")
            #expect(device.headerInICloudKeychain(OldAppData.serverId) == Self.newHeader)
            await SmallFilesCoordinator.shared.waitForPendingWrites()
        }
    }

    // MARK: Before The Key Is Here

    /// The key of another device is still on its way, only its file is here. `change` is made in the model's page.
    @MainActor
    private static func withKeyOnItsWay(
        _ label: String, _ change: @escaping (inout CloudModel) -> Void, then body: (_ device: SyncedDevice, _ id: String, _ area: any DataArea, _ deliver: () throws -> Void) async throws -> Void,
    ) async throws {
        try await SyncedDevice.with(label) { device in
            let area = try await device.open(), id = UUID().uuidString
            try SmallFileStore.save(CloudModelFile(
                objectId: id, deviceId: "other", model_identifier: "m", model_list_endpoint: "", creation: OldAppData.date, modified: OldAppData.date,
                endpoint: "https://api.example.invalid/v1/chat/completions", name: "Theirs", modifiedMs: ConversationTimestamp.milliseconds(of: OldAppData.date), hasSecret: true,
            ), in: area)
            await SmallFilesCoordinator.shared.reloadNow(kinds: [.model])
            try #require(ModelManager.shared.cloudModelSecretStatus(for: id) == .missingOnDevice)

            ModelManager.shared.editCloudModel(identifier: id, updatesSecrets: true, block: change)
            await SmallFilesCoordinator.shared.waitForPendingWrites()
            #expect(device.idsInICloudKeychain.isEmpty, "it would take the place of the key everywhere")
            #expect(SmallFileStore.loadOne(CloudModelFile.self, id: id, in: area)?.hasSecret == true)
            let theirs = ModelSecret(token: "their-key", headers: ["X-Org": "theirs", "X-Team": "a"], boundEndpointOrigin: "https://api.example.invalid")
            try await body(device, id, area) {
                try device.keychain.setRaw(JSONEncoder().encode(theirs), service: SecretStore.modelSecretService, account: id, synchronizable: true)
            }
        }
    }

    @Test @MainActor
    func `changing the headers of a model whose key has not come yet does not take the key from any device`() async throws {
        try await Self.withKeyOnItsWay("waits-headers") { $0.update(\.headers, to: ["X-Org": "mine"]) } then: { device, id, _, deliver in
            func model() -> CloudModel? { ModelManager.shared.cloudModel(identifier: id) }
            #expect(model()?.headers == ["X-Org": "mine"] && model()?.token == "")
            // Going on in the page keeps them.
            ModelManager.shared.editCloudModel(identifier: id) { $0.update(\.name, to: "Renamed") }
            ModelManager.shared.editCloudModel(identifier: id) { $0.update(\.bodyFields, to: #"{"top_k":40}"#) }
            await SmallFilesCoordinator.shared.waitForPendingWrites()
            #expect(device.idsInICloudKeychain.isEmpty && model()?.headers == ["X-Org": "mine"])

            try deliver()
            #expect(model()?.token == "their-key" && model()?.headers == ["X-Org": "mine", "X-Team": "a"])
            #expect(ModelManager.shared.cloudModelSecretStatus(for: id) == .available)
            ModelManager.shared.editCloudModel(identifier: id) { $0.update(\.name, to: "Again") }
            await SmallFilesCoordinator.shared.waitForPendingWrites()
            #expect(model()?.token == "their-key" && model()?.headers == ["X-Org": "mine", "X-Team": "a"])
            #expect(device.modelKeyInICloudKeychain(id) == "their-key")
        }
    }

    @Test(arguments: [true, false]) @MainActor
    func `closing the editor of a key that has not come yet, or taking headers away again, leaves the key alone`(hasHeaders: Bool) async throws {
        try await Self.withKeyOnItsWay("waits-empty-\(hasHeaders)") {
            if hasHeaders { $0.update(\.headers, to: ["X-Org": "mine"]) } else { $0.update(\.token, to: "") }
        } then: { device, id, area, deliver in
            if hasHeaders {
                ModelManager.shared.editCloudModel(identifier: id, updatesSecrets: true) { $0.update(\.headers, to: [:]) }
                await SmallFilesCoordinator.shared.waitForPendingWrites()
                #expect(device.idsInKeychain.isEmpty)
            }
            #expect(SmallFileStore.loadOne(CloudModelFile.self, id: id, in: area)?.hasSecret == true)
            #expect(ModelManager.shared.cloudModelSecretStatus(for: id) == .missingOnDevice)
            try deliver()
            #expect(ModelManager.shared.cloudModel(identifier: id)?.token == "their-key")
            #expect(ModelManager.shared.cloudModel(identifier: id)?.headers == ["X-Org": "theirs", "X-Team": "a"])
        }
    }

    @Test @MainActor
    func `a key entered after the headers replaces the one that was on its way`() async throws {
        try await Self.withKeyOnItsWay("waits-entered") { $0.update(\.headers, to: ["X-Org": "mine"]) } then: { device, id, _, _ in
            ModelManager.shared.editCloudModel(identifier: id, updatesSecrets: true) { $0.update(\.token, to: "typed-key") }
            await SmallFilesCoordinator.shared.waitForPendingWrites()
            #expect(ModelManager.shared.cloudModel(identifier: id)?.token == "typed-key")
            #expect(ModelManager.shared.cloudModel(identifier: id)?.headers == ["X-Org": "mine"])
            #expect(device.modelKeyInICloudKeychain(id) == "typed-key" && device.idsInKeychain == device.idsInICloudKeychain)
        }
    }

    /// Another device has the same file and iCloud Keychain, but not what only this one keeps: it sends nothing with the
    /// placeholder in the file, until the secret is entered there as well (`enter`).
    @MainActor
    private static func expectMissingOnAnotherDevice(
        _ id: String, _ device: SyncedDevice, key: String, _ enter: @escaping (inout CloudModel) -> Void,
    ) async throws {
        let manager = ModelManager.shared
        try device.keychain.delete(service: SecretStore.modelSecretService, account: id, synchronizable: false).get()
        #expect(manager.cloudModel(identifier: id)?.token == key)
        #expect(manager.cloudModelSecretStatus(for: id) == .missingOnDevice)
        #expect(throws: CloudModelSecretError.self) { try manager.ensureCloudModelSecretAvailable(for: id) }
        manager.editCloudModel(identifier: id, updatesSecrets: true, block: enter)
        await SmallFilesCoordinator.shared.waitForPendingWrites()
        #expect(manager.cloudModelSecretStatus(for: id) == .available)
        #expect(throws: Never.self) { try manager.ensureCloudModelSecretAvailable(for: id) }
        #expect(device.modelKeyInICloudKeychain(id) == key)
    }

    enum EnteredAroundTheKey: CaseIterable, Sendable { case body, address }

    @Test(arguments: EnteredAroundTheKey.allCases) @MainActor
    func `a secret entered in the body or the address before the key has come does not take the key from any device`(_ place: EnteredAroundTheKey) async throws {
        let address = "https://api.example.invalid/v1/chat/completions"
        let enter: (inout CloudModel) -> Void = {
            switch place {
            case .body: $0.update(\.bodyFields, to: #"{"api_key":"my-secret"}"#)
            case .address: $0.update(\.endpoint, to: address + "?api_key=my-secret")
            }
        }
        try await Self.withKeyOnItsWay("waits-\(place)", enter) { device, id, area, deliver in
            func model() -> CloudModel? { ModelManager.shared.cloudModel(identifier: id) }
            func hasEntered() -> Bool { (place == .body ? model()?.bodyFields : model()?.endpoint)?.contains("my-secret") == true }
            #expect(hasEntered())
            let text = try String(decoding: Data(contentsOf: SmallFileKind.model.fileURL(in: area, id: id)), as: UTF8.self)
            #expect(!text.contains("my-secret"))

            try deliver()
            #expect(model()?.token == "their-key" && model()?.headers == ["X-Org": "theirs", "X-Team": "a"])
            #expect(hasEntered())
            // The entry for all devices is not written again: a newer one may be on its way, and it is for the server it was entered for.
            func shared() -> Data? { device.keychain.storedItem(service: SecretStore.modelSecretService, account: id, synchronizable: true)?.data }
            let before = try #require(shared())
            ModelManager.shared.editCloudModel(identifier: id) { $0.update(\.name, to: "Renamed") }
            await SmallFilesCoordinator.shared.waitForPendingWrites()
            #expect(shared() == before)
            #expect(model()?.token == "their-key" && hasEntered())
            try await Self.expectMissingOnAnotherDevice(id, device, key: "their-key", enter)
        }
    }

    @Test(arguments: EnteredAroundTheKey.allCases) @MainActor
    func `nothing is sent while the secret in the body or the address is not on this device`(_ place: EnteredAroundTheKey) async throws {
        try await Self.withKeyOnItsWay("placeholder-\(place)") { $0.update(\.name, to: "Renamed") } then: { device, id, area, deliver in
            let manager = ModelManager.shared
            var file = try #require(SmallFileStore.loadOne(CloudModelFile.self, id: id, in: area))
            let missing = CloudModelSecretSanitizer.secretPlaceholder
            switch place {
            case .body: file.bodyFields = #"{"api_key":"\#(missing)"}"#
            case .address: file.endpoint += "?api_key=\(missing)"
            }
            file.modifiedMs = file.effectiveModifiedMs + 1000
            try SmallFileStore.save(file, in: area)
            await SmallFilesCoordinator.shared.reloadNow(kinds: [.model])
            try deliver()
            #expect(manager.cloudModel(identifier: id)?.token == "their-key")
            #expect(manager.cloudModelSecretStatus(for: id) == .missingOnDevice)
            #expect(throws: CloudModelSecretError.self) { try manager.ensureCloudModelSecretAvailable(for: id) }

            var theirs = try #require(device.secretStore.readModelSecret(for: id))
            if place == .body { theirs.bodyFieldSecrets = ["api_key": "s"] } else { theirs.endpointQuerySecrets = ["api_key": "s"] }
            try device.secretStore.writeModelSecret(theirs, for: id)
            #expect(manager.cloudModelSecretStatus(for: id) == .available)
            #expect(throws: Never.self) { try manager.ensureCloudModelSecretAvailable(for: id) }
        }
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
