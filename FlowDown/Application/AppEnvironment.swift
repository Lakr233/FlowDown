import Foundation
import os
import Storage

nonisolated enum AppEnvironment {
    nonisolated struct Container: @unchecked Sendable {
        nonisolated let legacyDatabase: any LegacyDatabaseReading

        nonisolated init(legacyDatabase: any LegacyDatabaseReading) {
            self.legacyDatabase = legacyDatabase
        }

        nonisolated var isLegacyDatabaseReadOnly: Bool { legacyDatabase.isReadOnly }

        /// Builds the 6.0 data-area container backed strictly by `legacyDatabase` (e.g. `LegacySQLiteReader`).
        nonisolated static func makeLiveForDataArea(
            legacyDatabase: any LegacyDatabaseReading,
            isRunningTests: Bool,
        ) -> AppEnvironment.Container {
            #if DEBUG
                if !isRunningTests {
                    assert((Bundle.main.infoDictionary?["UIApplicationSupportsMultipleScenes"] as? Bool) == false)
                }
            #endif
            return Container(legacyDatabase: legacyDatabase)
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
    }

    /// After the 5.x database was deleted: a reader only looks once whether there is one.
    nonisolated static func lookAgainForLegacyDatabase() {
        let database = current.legacyDatabase
        database.close()
        bootstrap(Container(legacyDatabase: LegacySQLiteReader(databaseDir: database.databaseDir, readsDamaged: true)))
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
        let isRunningTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        let reader = LegacySQLiteReader.main()
        Logger.database.infoFile(
            "[*] legacy database reader (SQLite3 read-only): \(reader.databaseLocation) (exists=\(reader.hasBackingDatabase))",
        )
        return makeLiveForDataArea(legacyDatabase: reader, isRunningTests: isRunningTests)
    }
}

/// The 5.x database for everything that reads it: empty once nothing of it belongs into the data area in use
/// (`DataAreaMigrationCoordinator.oldDatabase`), and until that area is open unless nothing was moved yet
/// (`oldDatabaseWhileOpening`). What the launch made before is loaded again then, and the whole file is not read only to find
/// that nothing is left in it. The database as it is on disk is `AppEnvironment.current.legacyDatabase`.
nonisolated var legacyDB: any LegacyDatabaseReading {
    guard FDConvSession.rootState() != .opening else {
        return DataAreaMigrationCoordinator.shared.oldDatabaseWhileOpening(AppEnvironment.current.legacyDatabase)
    }
    return DataAreaMigrationCoordinator.shared.oldDatabase(AppEnvironment.current.legacyDatabase, for: FDConvDataArea.activeArea)
}
