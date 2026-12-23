@testable import FlowDown
import Foundation
@testable import Storage
import Testing

@Suite(.serialized, .globalAppState)
struct MCPServerDeviceEnabledStoreTests {
    private let key = "MCP.Server.EnabledByID.Test"

    private func withIsolatedStore(
        routes: [String: [any MCPConnectionControlling]] = [:],
        _ body: (MCPService, MCPServerDeviceEnabledStore, UserDefaults, MCPServiceFixture) async throws -> Void,
    ) async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        let service = MCPService.shared
        let originalStore = service.enabledStore
        let suite = "MCPServerDeviceEnabledStoreTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let store = MCPServerDeviceEnabledStore(defaults: defaults, key: key)
        service.enabledStore = store
        let fixture = MCPServiceFixture(service: service, routes: routes)
        defer {
            fixture.tearDown()
            service.enabledStore = originalStore
            defaults.removePersistentDomain(forName: suite)
        }
        try await body(service, store, defaults, fixture)
    }

    @Test
    func store_missingKeyDefaultsToFalseAndPersistsAcrossInstances() throws {
        let suite = "MCPServerDeviceEnabledStoreTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = MCPServerDeviceEnabledStore(defaults: defaults, key: key)
        #expect(!store.isEnabled(for: "unknown-server") && store.storedState(for: "unknown-server") == nil && store.enabledServerIDs().isEmpty)

        store.setEnabled(true, for: "server-a")
        store.setEnabled(false, for: "server-b")

        let reloaded = MCPServerDeviceEnabledStore(defaults: defaults, key: key)
        #expect(reloaded.isEnabled(for: "server-a") && !reloaded.isEnabled(for: "server-b") && !reloaded.isEnabled(for: "server-c"))
        #expect(reloaded.storedState(for: "server-a") == true && reloaded.storedState(for: "server-b") == false && reloaded.enabledServerIDs() == ["server-a"])

        reloaded.remove(serverID: "server-a")
        #expect(!reloaded.isEnabled(for: "server-a") && reloaded.storedState(for: "server-a") == nil)

        reloaded.purge(keeping: [])
        #expect(defaults.object(forKey: key) == nil)
    }

    @Test
    func syncedOrDisabledServers_doNotAutoConnect() async throws {
        let syncedURL = "https://synced-\(UUID().uuidString).example.com/mcp"
        let syncedSpy = MCPTestSpy(toolNames: ["synced_tool"])
        try await withIsolatedStore(routes: [syncedURL: [syncedSpy]]) { service, _, defaults, fixture in
            let synced = try await fixture.insertSyncedServer(name: "Synced MCP", endpoint: syncedURL, isEnabled: true)
            #expect(!service.isEnabled(for: synced.id) && MCPServerDeviceEnabledStore(defaults: defaults, key: key).storedState(for: synced.id) == nil)
            try await Task.sleep(for: .milliseconds(150))
            await service.prepareForConversation()
            #expect(syncedSpy.connectCount == 0)
            #expect(await !MCPTest.isCommitted(synced.id, in: service))
        }

        let disabledURL = "https://disabled-ensure-\(UUID().uuidString).example.com/mcp"
        let disabledSpy = MCPTestSpy(toolNames: ["never"])
        try await withIsolatedStore(routes: [disabledURL: [disabledSpy]]) { service, _, _, fixture in
            let server = fixture.createServer(name: "Disabled Ensure MCP", endpoint: disabledURL, isEnabled: false)
            service.ensureOrReconnect(server.id)
            try await Task.sleep(for: .milliseconds(150))
            #expect(disabledSpy.connectCount == 0)
            #expect(await !MCPTest.isCommitted(server.id, in: service))
        }
    }

    @Test
    func setEnabled_persistsLocallyWithoutMutatingDatabaseOrTriggeringSync() async throws {
        let endpoint = "https://nosync-\(UUID().uuidString).example.com/mcp"
        let spy = MCPTestSpy(toolNames: ["ping"])
        try await withIsolatedStore(routes: [endpoint: [spy]]) { service, _, defaults, fixture in
            let server = try await fixture.insertSyncedServer(name: "Local Toggle MCP", endpoint: endpoint, isEnabled: false)
            let area = try #require(SmallFilesCoordinator.shared.activeArea ?? FDConvDataArea.activeArea)
            let fileURL = SmallFileKind.mcp.fileURL(in: area, id: server.id)
            let initialBytes = try Data(contentsOf: fileURL)
            let initialModified = try #require(service.server(with: server.id)).modified

            service.setEnabled(false, for: server.id)
            await SmallFilesCoordinator.shared.waitForPendingWrites()
            let afterDisable = try #require(service.server(with: server.id))
            #expect(afterDisable.isEnabled == false && afterDisable.modified == initialModified)
            #expect(try Data(contentsOf: fileURL) == initialBytes)

            service.setEnabled(true, for: server.id)
            #expect(await MCPTest.eventually { spy.connectCount == 1 })
            await SmallFilesCoordinator.shared.waitForPendingWrites()
            #expect(MCPServerDeviceEnabledStore(defaults: defaults, key: key).isEnabled(for: server.id))
            #expect(try #require(service.server(with: server.id)).isEnabled == false)
            #expect(try Data(contentsOf: fileURL) == initialBytes)
        }
    }

    @Test
    func createRemoveAndPurge_managePerDeviceEntries() async throws {
        let endpoint = "https://created-\(UUID().uuidString).example.com/mcp"
        try await withIsolatedStore(routes: [endpoint: [MCPTestSpy(toolNames: ["create_tool"])]]) { service, store, _, fixture in
            let created = fixture.createServer(name: "Created Locally", endpoint: endpoint)
            #expect(service.isEnabled(for: created.id) && store.storedState(for: created.id) == true)

            let otherSuite = "MCPServerDeviceEnabledStoreTests.OtherDevice.\(UUID().uuidString)"
            let otherDefaults = try #require(UserDefaults(suiteName: otherSuite))
            defer { otherDefaults.removePersistentDomain(forName: otherSuite) }
            let otherStore = MCPServerDeviceEnabledStore(defaults: otherDefaults, key: key)
            #expect(!otherStore.isEnabled(for: created.id) && otherStore.storedState(for: created.id) == nil)

            let removable = fixture.createServer(name: "Removable MCP", endpoint: "https://remove-\(UUID().uuidString).example.com/mcp", isEnabled: false)
            #expect(store.storedState(for: removable.id) == false)

            let orphanedID = "orphaned-\(UUID().uuidString)"
            store.setEnabled(true, for: orphanedID)
            #expect(store.isEnabled(for: orphanedID))

            service.purgeOrphanedEnabledStates()
            #expect(store.storedState(for: orphanedID) == true && store.storedState(for: removable.id) == false)

            service.remove(removable.id)
            await SmallFilesCoordinator.shared.waitForPendingWrites()
            await MainActor.run {}
            #expect(store.storedState(for: removable.id) == nil && !service.isEnabled(for: removable.id))
        }
    }

    @Test
    func prepareForConversationAndGetAllTools_followPerDeviceEnabledState() async throws {
        let onURL = "https://device-on-\(UUID().uuidString).example.com/mcp"
        let offURL = "https://device-off-\(UUID().uuidString).example.com/mcp"
        let onSpy = MCPTestSpy(toolNames: ["active_tool"])
        let offSpy = MCPTestSpy(toolNames: ["inactive_tool"])
        try await withIsolatedStore(routes: [onURL: [onSpy], offURL: [offSpy]]) { service, _, _, fixture in
            let enabled = try await fixture.insertSyncedServer(name: "Locally Enabled", endpoint: onURL, isEnabled: false)
            let disabled = try await fixture.insertSyncedServer(name: "Locally Disabled", endpoint: offURL, isEnabled: true)
            service.setEnabled(true, for: enabled.id)
            service.updateFromDatabase()

            await service.prepareForConversation()
            #expect(onSpy.connectCount == 1 && offSpy.connectCount == 0)

            let before = await service.getAllTools()
            #expect(before.contains { $0.serverID == enabled.id && $0.name == "active_tool" } && !before.contains { $0.serverID == disabled.id })

            service.setEnabled(false, for: enabled.id)
            #expect(await MCPTest.eventually { await !MCPTest.isCommitted(enabled.id, in: service) })
            #expect(await !service.getAllTools().contains { $0.serverID == enabled.id })
        }
    }
}
