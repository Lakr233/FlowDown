@testable import FlowDown
import Foundation
import MCP
import os
@testable import Storage
import Testing

@Suite(.serialized)
struct MCPServerDeviceEnabledStoreTests {
    @Test
    func store_missingKeyDefaultsToFalseAndPersistsAcrossInstances() throws {
        let suiteName = "MCPServerDeviceEnabledStoreTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let key = "MCP.Server.EnabledByID.Test"
        let store = MCPServerDeviceEnabledStore(defaults: defaults, key: key)

        #expect(!store.isEnabled(for: "unknown-server"))
        #expect(store.storedState(for: "unknown-server") == nil)
        #expect(store.enabledServerIDs().isEmpty)

        store.setEnabled(true, for: "server-a")
        store.setEnabled(false, for: "server-b")

        let reloaded = MCPServerDeviceEnabledStore(defaults: defaults, key: key)
        #expect(reloaded.isEnabled(for: "server-a"))
        #expect(!reloaded.isEnabled(for: "server-b"))
        #expect(!reloaded.isEnabled(for: "server-c"))
        #expect(reloaded.storedState(for: "server-a") == true)
        #expect(reloaded.storedState(for: "server-b") == false)
        #expect(reloaded.enabledServerIDs() == ["server-a"])

        reloaded.remove(serverID: "server-a")
        #expect(!reloaded.isEnabled(for: "server-a"))
        #expect(reloaded.storedState(for: "server-a") == nil)

        reloaded.purge(keeping: [])
        #expect(defaults.object(forKey: key) == nil)
    }

    @Test
    func syncedOrPreExistingServer_defaultsToDisabledAndDoesNotAutoConnect() async throws {
        try await withIsolatedEnabledStore { service, _, defaults, key in
            let endpoint = "https://synced-\(UUID().uuidString).example.com/mcp"
            let spy = DeviceEnabledConnectionSpy(toolNames: ["synced_tool"])
            let originalFactory = service.connectionFactory
            service.connectionFactory = { server in
                server.endpoint == endpoint ? spy : originalFactory(server)
            }

            let syncedServer = ModelContextServer(
                name: "Synced MCP",
                endpoint: endpoint,
                isEnabled: true,
            )
            sdb.modelContextServerPut(objects: [syncedServer], skipSync: true)
            service.updateFromDatabase()
            defer {
                service.connectionFactory = originalFactory
                service.remove(syncedServer.id)
            }

            #expect(!service.isEnabled(for: syncedServer.id))
            #expect(MCPServerDeviceEnabledStore(defaults: defaults, key: key).storedState(for: syncedServer.id) == nil)

            try await Task.sleep(for: .milliseconds(150))
            await service.prepareForConversation()

            #expect(spy.connectCount == 0)
            let committed = await MainActor.run { service.connections[syncedServer.id] != nil }
            #expect(!committed)
        }
    }

    @Test
    func setEnabled_persistsLocallyWithoutMutatingDatabaseOrTriggeringSync() async throws {
        try await withIsolatedEnabledStore { service, _, defaults, key in
            let endpoint = "https://nosync-\(UUID().uuidString).example.com/mcp"
            let spy = DeviceEnabledConnectionSpy(toolNames: ["ping"])
            let originalFactory = service.connectionFactory
            service.connectionFactory = { server in
                server.endpoint == endpoint ? spy : originalFactory(server)
            }

            // Insert directly with skipSync: true and DB isEnabled == false to
            // confirm toggling UserDefaults never flips the DB column or
            // enqueues a CloudKit upload.
            let server = ModelContextServer(
                name: "Local Toggle MCP",
                endpoint: endpoint,
                isEnabled: false,
            )
            sdb.modelContextServerPut(objects: [server], skipSync: true)
            service.updateFromDatabase()
            defer {
                service.connectionFactory = originalFactory
                service.remove(server.id)
            }

            let initialModified = try #require(service.server(with: server.id)).modified
            #expect(!sdb.pendingUploadList(tables: [ModelContextServer.tableName]).contains { $0.objectId == server.id })

            // Disabling an already-disconnected server leaves DB untouched.
            service.setEnabled(false, for: server.id)
            let afterDisable = try #require(service.server(with: server.id))
            #expect(afterDisable.isEnabled == false)
            #expect(afterDisable.modified == initialModified)
            #expect(!sdb.pendingUploadList(tables: [ModelContextServer.tableName]).contains { $0.objectId == server.id })

            // Enabling persists in UserDefaults and still never mutates DB
            // `isEnabled` or enqueues a CloudKit sync upload.
            service.setEnabled(true, for: server.id)
            #expect(await eventually { spy.connectCount == 1 })
            let reloaded = MCPServerDeviceEnabledStore(defaults: defaults, key: key)
            #expect(reloaded.isEnabled(for: server.id))
            let afterEnable = try #require(service.server(with: server.id))
            #expect(afterEnable.isEnabled == false)
            #expect(!sdb.pendingUploadList(tables: [ModelContextServer.tableName]).contains { $0.objectId == server.id })
        }
    }

    @Test
    func create_enablesOnThisDeviceWhileAnotherDeviceDefaultsToDisabled() async throws {
        try await withIsolatedEnabledStore { service, store, _, key in
            let endpoint = "https://created-\(UUID().uuidString).example.com/mcp"
            let spy = DeviceEnabledConnectionSpy(toolNames: ["create_tool"])
            let originalFactory = service.connectionFactory
            service.connectionFactory = { server in
                server.endpoint == endpoint ? spy : originalFactory(server)
            }

            let server = service.create { server in
                server.update(\.name, to: "Created Locally")
                server.update(\.endpoint, to: endpoint)
            }
            defer {
                service.connectionFactory = originalFactory
                service.remove(server.id)
            }

            #expect(service.isEnabled(for: server.id))
            #expect(store.storedState(for: server.id) == true)

            let otherSuiteName = "MCPServerDeviceEnabledStoreTests.OtherDevice.\(UUID().uuidString)"
            let otherDefaults = try #require(UserDefaults(suiteName: otherSuiteName))
            defer { otherDefaults.removePersistentDomain(forName: otherSuiteName) }
            let otherDeviceStore = MCPServerDeviceEnabledStore(defaults: otherDefaults, key: key)

            #expect(!otherDeviceStore.isEnabled(for: server.id))
            #expect(otherDeviceStore.storedState(for: server.id) == nil)
        }
    }

    @Test
    func removeAndPurge_clearUserDefaultsEntries() async throws {
        try await withIsolatedEnabledStore { service, store, _, _ in
            let server = service.create { server in
                server.update(\.name, to: "Removable MCP")
                server.update(\.endpoint, to: "https://remove-\(UUID().uuidString).example.com/mcp")
                server.update(\.isEnabled, to: false)
            }
            #expect(store.storedState(for: server.id) == false)

            let orphanedID = "orphaned-\(UUID().uuidString)"
            store.setEnabled(true, for: orphanedID)
            #expect(store.isEnabled(for: orphanedID))

            service.purgeOrphanedEnabledStates()
            #expect(store.storedState(for: orphanedID) == nil)
            #expect(store.storedState(for: server.id) == false)

            service.remove(server.id)
            #expect(store.storedState(for: server.id) == nil)
            #expect(!service.isEnabled(for: server.id))
        }
    }

    @Test
    func ensureOrReconnect_doesNotConnectDisabledServer() async throws {
        try await withIsolatedEnabledStore { service, _, _, _ in
            let endpoint = "https://disabled-ensure-\(UUID().uuidString).example.com/mcp"
            let spy = DeviceEnabledConnectionSpy(toolNames: ["never"])
            let originalFactory = service.connectionFactory
            service.connectionFactory = { server in
                server.endpoint == endpoint ? spy : originalFactory(server)
            }

            let server = service.create { server in
                server.update(\.name, to: "Disabled Ensure MCP")
                server.update(\.endpoint, to: endpoint)
                server.update(\.isEnabled, to: false)
            }
            defer {
                service.connectionFactory = originalFactory
                service.remove(server.id)
            }

            service.ensureOrReconnect(server.id)
            try await Task.sleep(for: .milliseconds(150))

            #expect(spy.connectCount == 0)
            let committed = await MainActor.run { service.connections[server.id] != nil }
            #expect(!committed)
        }
    }

    @Test
    func prepareForConversationAndGetAllTools_followPerDeviceEnabledState() async throws {
        try await withIsolatedEnabledStore { service, _, _, _ in
            let enabledEndpoint = "https://device-on-\(UUID().uuidString).example.com/mcp"
            let disabledEndpoint = "https://device-off-\(UUID().uuidString).example.com/mcp"
            let enabledSpy = DeviceEnabledConnectionSpy(toolNames: ["active_tool"])
            let disabledSpy = DeviceEnabledConnectionSpy(toolNames: ["inactive_tool"])
            let originalFactory = service.connectionFactory
            service.connectionFactory = { server in
                if server.endpoint == enabledEndpoint { return enabledSpy }
                if server.endpoint == disabledEndpoint { return disabledSpy }
                return originalFactory(server)
            }

            // Server 1 has DB isEnabled == false, but is enabled in THIS device's UserDefaults.
            let locallyEnabled = ModelContextServer(
                name: "Locally Enabled",
                endpoint: enabledEndpoint,
                isEnabled: false,
            )
            // Server 2 has DB isEnabled == true, but has NO entry in THIS device's UserDefaults.
            let locallyDisabled = ModelContextServer(
                name: "Locally Disabled",
                endpoint: disabledEndpoint,
                isEnabled: true,
            )
            sdb.modelContextServerPut(objects: [locallyEnabled, locallyDisabled], skipSync: true)
            service.setEnabled(true, for: locallyEnabled.id)
            service.updateFromDatabase()
            defer {
                service.connectionFactory = originalFactory
                service.remove(locallyEnabled.id)
                service.remove(locallyDisabled.id)
            }

            await service.prepareForConversation()

            #expect(enabledSpy.connectCount == 1)
            #expect(disabledSpy.connectCount == 0)

            let toolsBefore = await service.getAllTools()
            #expect(toolsBefore.contains { $0.serverID == locallyEnabled.id && $0.name == "active_tool" })
            #expect(!toolsBefore.contains { $0.serverID == locallyDisabled.id })

            // Turning it off locally disconnects and hides its tools.
            service.setEnabled(false, for: locallyEnabled.id)
            #expect(await eventually {
                await MainActor.run { service.connections[locallyEnabled.id] == nil }
            })
            let toolsAfter = await service.getAllTools()
            #expect(!toolsAfter.contains { $0.serverID == locallyEnabled.id })
        }
    }
}

private extension MCPServerDeviceEnabledStoreTests {
    func withIsolatedEnabledStore(
        _ body: (MCPService, MCPServerDeviceEnabledStore, UserDefaults, String) async throws -> Void,
    ) async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        let service = MCPService.shared
        let originalStore = service.enabledStore

        let suiteName = "MCPServerDeviceEnabledStoreTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        let key = "MCP.Server.EnabledByID.Test"
        let store = MCPServerDeviceEnabledStore(defaults: defaults, key: key)
        service.enabledStore = store

        defer {
            service.enabledStore = originalStore
            defaults.removePersistentDomain(forName: suiteName)
        }

        try await body(service, store, defaults, key)
    }
}

private func eventually(
    deadline: Duration = .seconds(10),
    _ condition: @escaping () async -> Bool,
) async -> Bool {
    let clock = ContinuousClock()
    let start = clock.now
    while clock.now - start < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(50))
    }
    return await condition()
}

private final class DeviceEnabledConnectionSpy: MCPConnectionControlling, @unchecked Sendable {
    private let toolNames: [String]
    private let state = OSAllocatedUnfairLock(initialState: (connected: false, connects: 0, disconnects: 0))

    init(toolNames: [String]) {
        self.toolNames = toolNames
    }

    var connectCount: Int { state.withLock { $0.connects } }
    var disconnectCount: Int { state.withLock { $0.disconnects } }
    var isConnected: Bool { state.withLock { $0.connected } }

    func connect() async throws {
        state.withLock {
            $0.connects += 1
            $0.connected = true
        }
    }

    func disconnect() {
        state.withLock {
            $0.connected = false
            $0.disconnects += 1
        }
    }

    func listToolInfos(serverID: ModelContextServer.ID, serverName: String) async throws -> [MCPToolInfo] {
        toolNames.map { toolName in
            MCPToolInfo(
                name: toolName,
                serverID: serverID,
                serverName: serverName,
            )
        }
    }

    func callTool(
        name _: String,
        arguments _: [String: Value]?
    ) async throws -> (content: [Tool.Content], isError: Bool?) {
        ([], nil)
    }
}
