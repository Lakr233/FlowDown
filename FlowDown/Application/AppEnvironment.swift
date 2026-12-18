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
        let usesConversationFile = ConversationSessionManager.usesConversationFile()
        if usesConversationFile || newValue.storage.isReadOnly {
            // 6.0 data-area path (step 3, commit 8): never attach CloudKit upload hooks or legacy DB-driven
            // conversation-file deletion callbacks.
            newValue.storage.detachSyncEngine()
            newValue.storage.conversationFilesRoot = nil
            return
        }
        Storage.setSyncEngine(newValue.syncEngine)
        // The files of conversations whose rows the database removes for good go on the list the launch clean-up reads,
        // switch on or off (review of commit 9, M-1). Not those of a data area (step 3): there deletion markers decide,
        // never the rows (`ConversationDeletion`).
        // Never waits for the data area (step 3, commit 3.5; the database may ask on the main thread): while it is being
        // opened the folder will be the data area's, so nothing is listed, as once it is open.
        newValue.storage.conversationFilesRoot = {
            guard let root = FDConvSession.packageRootWithoutWaiting() else { return nil }
            return DataAreaRegistry.area(containing: root) == nil ? root : nil
        }
    }
}

nonisolated extension AppEnvironment.Container {
    nonisolated static func live() throws -> AppEnvironment.Container {
        let usesConversationFile = ConversationSessionManager.usesConversationFile()
        let storage = if usesConversationFile {
            try Storage.db(readOnly: true)
        } else {
            try Storage.db()
        }
        return makeLive(
            storage: storage,
            usesConversationFile: usesConversationFile,
            isRunningTests: ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil,
        )
    }

    nonisolated static func makeLive(
        storage: Storage,
        usesConversationFile: Bool,
        isRunningTests: Bool,
    ) -> AppEnvironment.Container {
        #if DEBUG
            if !isRunningTests {
                assert((Bundle.main.infoDictionary?["UIApplicationSupportsMultipleScenes"] as? Bool) == false)
            }
        #endif
        if usesConversationFile {
            // 6.0 data-area path (step 3, commit 8): NEVER initialize a live CKSyncEngine and NEVER overwrite
            // `SyncEngine.isSyncEnabled` (which controls file-based iCloud Drive sync on 6.0, even on simulators).
            let syncEngine = SyncEngine(
                storage: storage,
                containerIdentifier: CloudKitConfig.containerIdentifier,
                mode: .mock,
                automaticallySync: false,
            )
            return .init(storage: storage, syncEngine: syncEngine)
        }
        let shouldUseMockSync = isRunningTests || !SyncEngine.isCloudSyncSupported(containerIdentifier: CloudKitConfig.containerIdentifier)
        if shouldUseMockSync { SyncEngine.setSyncEnabled(false) }
        let syncEngine = SyncEngine(
            storage: storage,
            containerIdentifier: CloudKitConfig.containerIdentifier,
            mode: shouldUseMockSync ? .mock : .live,
            automaticallySync: !shouldUseMockSync,
        )
        return .init(storage: storage, syncEngine: syncEngine)
    }
}

nonisolated var sdb: Storage { AppEnvironment.current.storage }
nonisolated var syncEngine: SyncEngine { AppEnvironment.current.syncEngine }
