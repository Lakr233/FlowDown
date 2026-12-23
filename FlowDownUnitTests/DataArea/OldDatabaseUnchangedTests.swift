import Foundation
@testable import Storage
import Testing

/// While the old iCloud history cannot be read, every launch runs the migration again. It must not read the whole 5.x
/// database for that when nothing was written to it. `isOpen` tells: every query opens it, and nothing here closes it.
@Suite(.serialized, .globalAppState)
struct OldDatabaseUnchangedTests {
    private struct Puller: LegacyCloudKitPulling {
        var isOnline = false
        func pull(sinceChangeToken _: Data?, force _: Bool, timeout _: TimeInterval) async -> LegacyCloudKitPullResult {
            isOnline ? .completed(LegacyPullDelta()) : .deferred("offline")
        }
    }

    private final class Device {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("fd-old-unchanged-\(UUID().uuidString)", isDirectory: true)
        let reader: LegacySQLiteReader
        let area: any DataArea
        var stateURL: URL { MigrationStateStore.fileURL(for: area) }

        init(_ sandbox: DataAreaSandbox) throws {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Self.write("First", in: folder)
            reader = LegacySQLiteReader(databaseDir: folder)
            area = try sandbox.setup(sandbox.environment(iCloud: true, syncEnabled: true)).area
        }

        static func write(_ title: String, in folder: URL) throws {
            let database = try SQLiteTestSeeder(databaseDir: folder)
            defer { database.close() }
            let id = UUID().uuidString
            _ = try database.conversationMake {
                $0.update(\.objectId, to: id)
                $0.update(\.title, to: title)
            }
            _ = try database.makeMessage(with: id) {
                $0.update(\.role, to: .user)
                $0.update(\.document, to: "Hello")
            }
            try database.checkpointAndClose()
        }

        /// One launch; returns what it did and whether it opened the old database.
        func launch(
            isOnline: Bool = false,
            _ configure: (inout DataAreaMigrationOrchestrator.Configuration) -> Void = { _ in },
        ) async throws -> (result: MigrationRunResult, isOpened: Bool) {
            reader.close()
            var configuration = DataAreaMigrationOrchestrator.Configuration()
            configure(&configuration)
            let result = try await DataAreaMigrationOrchestrator(
                legacyReader: reader, area: area, migrationStateURL: stateURL,
                secretStore: SecretStore(backend: FakeKeychainBackend()), cloudPuller: Puller(isOnline: isOnline),
            ).run(configuration: configuration)
            return (result, reader.isOpen)
        }

        var chatCount: Int { FDConvStore.packages(root: area.conversationsURL).count }
    }

    private static func withMovedDatabase(_ label: String, _ body: (Device) async throws -> Void) async throws {
        let sandbox = try DataAreaSandbox(label)
        defer { sandbox.finish() }
        let device = try Device(sandbox)
        defer {
            device.reader.close()
            try? FileManager.default.removeItem(at: device.folder)
        }
        let first = try await device.launch()
        try #require(first.isOpened && first.result.legacyPullDeferred && first.result.state.conversationsCompleted)
        try #require(device.chatCount == 1)
        try await body(device)
    }

    @Test
    func `an old database nothing was written to is not opened again while the old iCloud history cannot be read`() async throws {
        try await Self.withMovedDatabase("old-unchanged") { device in
            let second = try await device.launch()
            #expect(second.result.legacyPullDeferred)
            #expect(!second.isOpened)
            #expect(device.chatCount == 1)
        }
    }

    @Test
    func `an old iCloud history without anything new is finished without opening the old database`() async throws {
        try await Self.withMovedDatabase("old-unchanged-online") { device in
            let second = try await device.launch(isOnline: true)
            #expect(second.result.state.legacyPullCompletedOnce && !second.result.state.pendingLegacyCloudPull)
            #expect(!second.isOpened)
        }
    }

    @Test
    func `control, what was written to the old database since is moved`() async throws {
        try await Self.withMovedDatabase("old-changed") { device in
            try Device.write("Second", in: device.folder)
            let second = try await device.launch()
            #expect(second.isOpened)
            #expect(device.chatCount == 2)
        }
    }

    @Test
    func `control, a failed conversation is tried again`() async throws {
        try await Self.withMovedDatabase("old-retry") { device in
            let id = try #require(MigrationStateStore.read(from: device.stateURL).completedConversations.keys.first)
            try MigrationStateStore.update(at: device.stateURL) { state in
                state.completedConversations = [:]
                state.failedItems[MigrationState.failureKey(kind: .conversation, id: id)] = MigrationFailureRecord(
                    kind: .conversation, id: id, title: "First", attempts: 1, lastError: "", lastAttemptMs: 0,
                )
            }
            let second = try await device.launch()
            #expect(second.isOpened)
            #expect(second.result.state.failedItems.isEmpty)
        }
    }

    @Test
    func `control, Migrate Data reads the old database`() async throws {
        try await Self.withMovedDatabase("old-by-hand") { device in
            let second = try await device.launch {
                $0.forceLegacyCloudPull = true
                $0.includeExhaustedRetries = true
            }
            #expect(second.isOpened)
        }
    }
}
