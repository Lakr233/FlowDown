import Foundation
import Storage

nonisolated enum AppEnvironment {
    nonisolated struct Container {
        nonisolated let storage: Storage
        nonisolated let syncEngine: SyncEngine
    }

    private static var container: Container?
    nonisolated static var isBootstrapped: Bool { container != nil }

    nonisolated static var current: Container {
        guard let container else { fatalError("Call AppEnvironment.bootstrap(_) before accessing dependencies.") }
        return container
    }

    nonisolated static func bootstrap(_ newValue: Container) {
        container = newValue
        Storage.setSyncEngine(newValue.syncEngine)
    }
}

nonisolated extension AppEnvironment.Container {
    nonisolated static func live() throws -> AppEnvironment.Container {
        let storage = try Storage.db()
        let isRunningTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        let shouldUseMockSync = isRunningTests || !SyncEngine.isCloudSyncSupported(containerIdentifier: CloudKitConfig.containerIdentifier)
        if shouldUseMockSync { SyncEngine.setSyncEnabled(false) }
        #if DEBUG
            assert((Bundle.main.infoDictionary?["UIApplicationSupportsMultipleScenes"] as? Bool) == false)
        #endif
        let syncEngine = SyncEngine(storage: storage, containerIdentifier: CloudKitConfig.containerIdentifier, mode: shouldUseMockSync ? .mock : .live, automaticallySync: !shouldUseMockSync)
        return .init(storage: storage, syncEngine: syncEngine)
    }
}

nonisolated var sdb: Storage { AppEnvironment.current.storage }
nonisolated var syncEngine: SyncEngine { AppEnvironment.current.syncEngine }
