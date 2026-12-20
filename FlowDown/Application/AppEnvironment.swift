import Foundation
import os
import Storage

nonisolated enum AppEnvironment {
    nonisolated struct Container: @unchecked Sendable {
        private final class LazyReadOnlyBacking: @unchecked Sendable {
            private let lock = OSAllocatedUnfairLock<(storage: Storage?, syncEngine: SyncEngine?)>(initialState: (nil, nil))
            private let makeStorage: @Sendable () -> Storage

            init(makeStorage: @escaping @Sendable () -> Storage) {
                self.makeStorage = makeStorage
            }

            var existingStorage: Storage? {
                lock.withLock { $0.storage }
            }

            var storage: Storage {
                lock.withLock { state in
                    if let existing = state.storage { return existing }
                    if ConversationSessionManager.usesConversationFile() {
                        Logger.database.errorFile("[AppEnvironment] unexpected lazy WCDB Storage open while 6.0 path is active")
                    }
                    let created = makeStorage()
                    state.storage = created
                    return created
                }
            }

            var syncEngine: SyncEngine {
                lock.withLock { state in
                    if let existing = state.syncEngine { return existing }
                    let resolvedStorage: Storage
                    if let existing = state.storage {
                        resolvedStorage = existing
                    } else {
                        if ConversationSessionManager.usesConversationFile() {
                            Logger.database.errorFile("[AppEnvironment] unexpected lazy SyncEngine open while 6.0 path is active")
                        }
                        resolvedStorage = makeStorage()
                        state.storage = resolvedStorage
                    }
                    let engine = SyncEngine(
                        storage: resolvedStorage,
                        containerIdentifier: CloudKitConfig.containerIdentifier,
                        mode: .mock,
                        automaticallySync: false,
                    )
                    state.syncEngine = engine
                    return engine
                }
            }
        }

        private enum Backing {
            case eager(storage: Storage, syncEngine: SyncEngine)
            case lazyReadOnly(LazyReadOnlyBacking)
        }

        nonisolated let legacyDatabase: any LegacyDatabaseReading
        private let backing: Backing

        nonisolated init(
            storage: Storage,
            syncEngine: SyncEngine,
            legacyDatabase: (any LegacyDatabaseReading)? = nil,
        ) {
            self.legacyDatabase = legacyDatabase ?? storage
            backing = .eager(storage: storage, syncEngine: syncEngine)
        }

        private init(
            legacyDatabase: any LegacyDatabaseReading,
            lazyBacking: LazyReadOnlyBacking,
        ) {
            self.legacyDatabase = legacyDatabase
            backing = .lazyReadOnly(lazyBacking)
        }

        nonisolated var isLegacyDatabaseReadOnly: Bool { legacyDatabase.isReadOnly }

        nonisolated var existingStorage: Storage? {
            switch backing {
            case let .eager(storage, _): storage
            case let .lazyReadOnly(lazy): lazy.existingStorage
            }
        }

        nonisolated var storage: Storage {
            switch backing {
            case let .eager(storage, _): storage
            case let .lazyReadOnly(lazy): lazy.storage
            }
        }

        nonisolated var syncEngine: SyncEngine {
            switch backing {
            case let .eager(_, syncEngine): syncEngine
            case let .lazyReadOnly(lazy): lazy.syncEngine
            }
        }

        /// Builds the 6.0 data-area container backed strictly by `legacyDatabase` (e.g. `LegacySQLiteReader`)
        /// without opening WCDB `Storage` or initializing `SyncEngine`.
        nonisolated static func makeLiveForDataArea(
            legacyDatabase: any LegacyDatabaseReading,
            isRunningTests: Bool,
        ) -> AppEnvironment.Container {
            #if DEBUG
                if !isRunningTests {
                    assert((Bundle.main.infoDictionary?["UIApplicationSupportsMultipleScenes"] as? Bool) == false)
                }
            #endif
            // 6.0 data-area path: NEVER eagerly open WCDB `Storage`, NEVER instantiate `CKSyncEngine`, and NEVER
            // overwrite `SyncSettings.isSyncEnabled` (which controls file-based iCloud Drive sync on 6.0).
            let lazyBacking = LazyReadOnlyBacking {
                try! Storage.db(readOnly: true)
            }
            return Container(legacyDatabase: legacyDatabase, lazyBacking: lazyBacking)
        }
    }

    private static let containerLock = OSAllocatedUnfairLock<Container?>(initialState: nil)
    nonisolated static var isBootstrapped: Bool { containerLock.withLock { $0 != nil } }

    nonisolated static var current: Container {
        guard let container = containerLock.withLock({ $0 }) else {
            fatalError("Call AppEnvironment.bootstrap(_) before accessing dependencies.")
        }
        return container
    }

    nonisolated static func bootstrap(_ newValue: Container) {
        containerLock.withLock { $0 = newValue }
        let usesConversationFile = ConversationSessionManager.usesConversationFile()
        if usesConversationFile || newValue.isLegacyDatabaseReadOnly {
            // 6.0 data-area path (step 3, commit 8): never attach CloudKit upload hooks or legacy DB-driven
            // conversation-file deletion callbacks, and never trigger lazy WCDB `Storage` opening.
            if let existingStorage = newValue.existingStorage {
                existingStorage.detachSyncEngine()
                existingStorage.conversationFilesRoot = nil
            }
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

    #if DEBUG
        @discardableResult
        nonisolated static func swapForTesting(_ newValue: Container?) -> Container? {
            let previous = containerLock.withLock { $0 }
            if let newValue {
                bootstrap(newValue)
            } else {
                containerLock.withLock { $0 = nil }
            }
            return previous
        }

        nonisolated static func restoreForTesting(_ previous: Container?) {
            containerLock.withLock { $0 = previous }
        }
    #endif
}

nonisolated extension AppEnvironment.Container {
    nonisolated static func live() throws -> AppEnvironment.Container {
        let usesConversationFile = ConversationSessionManager.usesConversationFile()
        let isRunningTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        if usesConversationFile {
            let reader = LegacySQLiteReader.main()
            Logger.database.infoFile(
                "[*] legacy database reader (SQLite3 read-only): \(reader.databaseLocation) (exists=\(reader.hasBackingDatabase))",
            )
            return makeLiveForDataArea(legacyDatabase: reader, isRunningTests: isRunningTests)
        }
        let storage = try Storage.db()
        return makeLive(
            storage: storage,
            usesConversationFile: false,
            isRunningTests: isRunningTests,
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
            // `SyncSettings.isSyncEnabled` (which controls file-based iCloud Drive sync on 6.0, even on simulators).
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

nonisolated var legacyDB: any LegacyDatabaseReading { AppEnvironment.current.legacyDatabase }
nonisolated var sdb: Storage { AppEnvironment.current.storage }
nonisolated var syncEngine: SyncEngine { AppEnvironment.current.syncEngine }
