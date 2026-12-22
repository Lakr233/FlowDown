import Foundation
import os
@testable import Storage
import Testing

/// The previous (5.x) iCloud history is read once, and an interrupted read continues where it stopped:
/// saved batches and change tokens (`LegacyPullStage`), the zone loop (`LegacyPullRunner`), and the migration run on top.
@Suite(.serialized, .globalAppState)
struct LegacyPullOnceTests {
    typealias Sandbox = DataAreaSandbox

    private static let zone = "FlowDownSync"
    private static let baseDate = Date(timeIntervalSince1970: 1_766_000_000)

    // MARK: Fakes

    /// A zone as a list of batches; the token after batch `n` is `"t<n>"`.
    private final class FakeCloud: LegacyZoneFetching, @unchecked Sendable {
        struct State {
            var zones: [String: [LegacyFetchedBatch]]
            var account = "user-a"
            /// Fails instead of serving this many batches from now on; `nil` never fails.
            var servesBeforeFailing: Int?
            var expiredTokens: Set<String> = []
            var undelivered: [String] = []
            /// `"<zone>:<token or nil>"` for every request.
            var requests: [String] = []
        }

        let state: OSAllocatedUnfairLock<State>

        init(_ zones: [String: [LegacyFetchedBatch]]) {
            state = OSAllocatedUnfairLock(initialState: State(zones: zones))
        }

        func takeRequests() -> [String] {
            state.withLock { s in
                defer { s.requests = [] }
                return s.requests
            }
        }

        func prepare(timeout _: TimeInterval) async throws -> String { state.withLock { $0.account } }

        func fetchBatch(zone: String, token: Data?, policy _: LegacyPullTimeoutPolicy, startedAt _: Date) async -> LegacyZoneFetchOutcome {
            state.withLock { s in
                let name = token.map { String(decoding: $0, as: UTF8.self) }
                s.requests.append("\(zone):\(name ?? "nil")")
                if let left = s.servesBeforeFailing {
                    guard left > 0 else { return .failed("offline") }
                    s.servesBeforeFailing = left - 1
                }
                if let name, s.expiredTokens.contains(name) { return .tokenExpired }
                guard let batches = s.zones[zone] else { return .zoneMissing }
                let done = name.flatMap { Int($0.dropFirst()) } ?? 0
                guard done < batches.count else {
                    return .batch(LegacyFetchedBatch(), token: token ?? Data("t0".utf8), moreComing: false, undelivered: [])
                }
                return .batch(
                    batches[done],
                    token: Data("t\(done + 1)".utf8),
                    moreComing: done + 1 < batches.count,
                    undelivered: s.undelivered,
                )
            }
        }
    }

    private struct RunnerPuller: LegacyCloudKitPulling {
        let cloud: FakeCloud

        func pull(sinceChangeToken _: Data?, force _: Bool, timeout _: TimeInterval) async -> LegacyCloudKitPullResult {
            .deferred("not used")
        }

        func pull(_ request: LegacyPullRequest) async -> LegacyCloudKitPullResult {
            await LegacyPullRunner(
                zoneNames: [LegacyPullOnceTests.zone],
                fetcher: cloud,
                policy: LegacyPullTimeoutPolicy(inactivityTimeout: request.timeout),
                stageFolder: request.stageFolder,
                force: request.force,
                onFetching: request.onFetching,
            ).run()
        }
    }

    private static func record(_ title: String, id: String) throws -> LegacyFetchedRecord {
        let conversation = Conversation(deviceId: "other-device")
        conversation.update(\.objectId, to: id)
        conversation.update(\.title, to: title)
        conversation.update(\.creation, to: baseDate)
        conversation.update(\.modified, to: baseDate)
        return try LegacyCloudKitTestRecord.serverRecord(for: conversation, tableName: Conversation.tableName).legacyFetched
    }

    private static func id(_ number: Int) -> String {
        // Package names hold the creation time and the first 8 characters.
        "d0d0d0d\(number)-0000-4000-8000-000000000000"
    }

    private static func history(_ count: Int) throws -> [LegacyFetchedBatch] {
        try (1 ... count).map { try LegacyFetchedBatch(records: [record("Chat \($0)", id: id($0))]) }
    }

    private static func withFolder(_ body: (URL) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("fd-pull-once-\(UUID().uuidString)", isDirectory: true)
        defer { LegacyPullStage.discard(folder) }
        try await body(folder)
    }

    private static func run(
        _ cloud: FakeCloud, in folder: URL, zones: [String] = [zone], force: Bool = false,
    ) async -> LegacyCloudKitPullResult {
        await LegacyPullRunner(
            zoneNames: zones, fetcher: cloud, policy: .init(inactivityTimeout: 60), stageFolder: folder, force: force,
        ).run()
    }

    private static func titles(_ result: LegacyCloudKitPullResult) -> [String]? {
        guard case let .completed(delta) = result else { return nil }
        return delta.conversations.map(\.title).sorted()
    }

    // MARK: Runner And Stage

    @Test
    func `an interrupted pull resumes from the saved token and returns the whole history`() async throws {
        try await Self.withFolder { folder in
            let cloud = try FakeCloud([Self.zone: Self.history(4)])
            cloud.state.withLock { $0.servesBeforeFailing = 2 }
            #expect(await Self.run(cloud, in: folder) == .deferred("offline"))
            #expect(cloud.takeRequests() == ["FlowDownSync:nil", "FlowDownSync:t1", "FlowDownSync:t2"])

            cloud.state.withLock { $0.servesBeforeFailing = nil }
            #expect(await Self.titles(Self.run(cloud, in: folder)) == ["Chat 1", "Chat 2", "Chat 3", "Chat 4"])
            #expect(cloud.takeRequests() == ["FlowDownSync:t2", "FlowDownSync:t3"])

            // Read to the end but not merged yet: nothing is read again.
            #expect(await Self.titles(Self.run(cloud, in: folder))?.count == 4)
            #expect(cloud.takeRequests().isEmpty)
        }
    }

    @Test
    func `a crash between saving records and saving the token loses and duplicates nothing`() async throws {
        try await Self.withFolder { folder in
            let history = try Self.history(3)
            let cloud = FakeCloud([Self.zone: history])
            cloud.state.withLock { $0.servesBeforeFailing = 1 }
            _ = await Self.run(cloud, in: folder)
            _ = cloud.takeRequests()

            // Batch 2 reached the disk, the checkpoint that counts it did not.
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            let stage = try LegacyPullStage(folder: folder)
            #expect(stage.zone(Self.zone).batches == 1)
            #expect(stage.zone(Self.zone).token == Data("t1".utf8))
            try encoder.encode(history[1]).write(to: stage.batchURL(zone: Self.zone, number: 2))

            cloud.state.withLock { $0.servesBeforeFailing = nil }
            #expect(await Self.titles(Self.run(cloud, in: folder)) == ["Chat 1", "Chat 2", "Chat 3"])
            #expect(cloud.takeRequests() == ["FlowDownSync:t1", "FlowDownSync:t2"])
        }
    }

    @Test
    func `the token does not move when the records cannot be saved`() async throws {
        try await Self.withFolder { folder in
            let stage = try LegacyPullStage(folder: folder)
            let batch = try Self.history(1)[0]
            // A newer pull owns the folder: the older one can no longer write.
            let successor = try LegacyPullStage(folder: folder)
            #expect(throws: LegacyPullStage.StageError.self) {
                try stage.append(batch, zone: Self.zone, token: Data("t1".utf8), finished: false)
            }
            #expect(stage.zone(Self.zone).token == nil)
            #expect(successor.isFresh)
            #expect(try LegacyPullStage(folder: folder).isFresh)
        }
    }

    @Test
    func `an expired token restarts only its zone from the beginning`() async throws {
        try await Self.withFolder { folder in
            let zones = ["First", Self.zone]
            let first = try [LegacyFetchedBatch(records: [Self.record("First zone", id: Self.id(9))])]
            let cloud = try FakeCloud(["First": first, Self.zone: Self.history(3)])
            cloud.state.withLock { $0.servesBeforeFailing = 3 }
            #expect(await Self.run(cloud, in: folder, zones: zones) == .deferred("offline"))
            _ = cloud.takeRequests()

            cloud.state.withLock {
                $0.servesBeforeFailing = nil
                $0.expiredTokens = ["t2"]
            }
            // The restarted read must get past t2 again.
            let fetcher = ExpiringOnce(cloud: cloud)
            let result = await LegacyPullRunner(
                zoneNames: zones, fetcher: fetcher, policy: .init(inactivityTimeout: 60), stageFolder: folder,
            ).run()
            #expect(Self.titles(result) == ["Chat 1", "Chat 2", "Chat 3", "First zone"])
            #expect(cloud.takeRequests() == ["FlowDownSync:t2", "FlowDownSync:nil", "FlowDownSync:t1", "FlowDownSync:t2"])
        }
    }

    /// Tokens stop being expired once one was refused.
    private struct ExpiringOnce: LegacyZoneFetching {
        let cloud: FakeCloud

        func prepare(timeout: TimeInterval) async throws -> String { try await cloud.prepare(timeout: timeout) }

        func fetchBatch(zone: String, token: Data?, policy: LegacyPullTimeoutPolicy, startedAt: Date) async -> LegacyZoneFetchOutcome {
            let outcome = await cloud.fetchBatch(zone: zone, token: token, policy: policy, startedAt: startedAt)
            if case .tokenExpired = outcome { cloud.state.withLock { $0.expiredTokens = [] } }
            return outcome
        }
    }

    @Test
    func `the latest batch decides about a record that changed while the pull was interrupted`() async throws {
        try await Self.withFolder { folder in
            func name(_ number: Int) -> String { "\(Self.id(number)):\(Conversation.tableName)" }
            let cloud = try FakeCloud([Self.zone: [
                LegacyFetchedBatch(
                    records: [Self.record("Old title", id: Self.id(1)), Self.record("Deleted later", id: Self.id(2))],
                    deletedRecordNames: [name(3)],
                ),
                LegacyFetchedBatch(
                    records: [Self.record("New title", id: Self.id(1)), Self.record("Saved again", id: Self.id(3))],
                    deletedRecordNames: [name(2)],
                ),
            ]])
            let result = await Self.run(cloud, in: folder)
            #expect(Self.titles(result) == ["New title", "Saved again"])
            guard case let .completed(delta) = result else { return }
            #expect(delta.deletedRecordKeys.map(\.objectId) == [Self.id(2)])
        }
    }

    @Test
    func `records iCloud cannot deliver hold the token back for a limited number of launches`() async throws {
        try await Self.withFolder { folder in
            let cloud = try FakeCloud([Self.zone: Self.history(1)])
            cloud.state.withLock { $0.undelivered = ["broken:Message"] }
            for _ in 1 ..< LegacyPullRunner.maxIncompleteAttempts {
                #expect(await Self.titles(Self.run(cloud, in: folder)) == nil)
                #expect(cloud.takeRequests() == ["FlowDownSync:nil"])
            }
            #expect(await Self.titles(Self.run(cloud, in: folder)) == ["Chat 1"])
        }
    }

    @Test
    func `saved batches of another iCloud account are not used`() async throws {
        try await Self.withFolder { folder in
            let cloud = try FakeCloud([Self.zone: Self.history(3)])
            cloud.state.withLock { $0.servesBeforeFailing = 2 }
            _ = await Self.run(cloud, in: folder)
            _ = cloud.takeRequests()
            let other = try FakeCloud([Self.zone: [LegacyFetchedBatch(records: [Self.record("Other account", id: Self.id(8))])]])
            other.state.withLock { $0.account = "user-b" }
            #expect(await Self.titles(Self.run(other, in: folder)) == ["Other account"])
            #expect(other.takeRequests() == ["FlowDownSync:nil"])
        }
    }

    @Test
    func `an unreadable saved batch makes the zone start over`() async throws {
        try await Self.withFolder { folder in
            let cloud = try FakeCloud([Self.zone: Self.history(2)])
            _ = await Self.run(cloud, in: folder)
            _ = cloud.takeRequests()
            try Data("garbage".utf8).write(to: LegacyPullStage(folder: folder).batchURL(zone: Self.zone, number: 1))
            #expect(await Self.titles(Self.run(cloud, in: folder)) == nil)
            #expect(await Self.titles(Self.run(cloud, in: folder)) == ["Chat 1", "Chat 2"])
            #expect(cloud.takeRequests() == ["FlowDownSync:nil", "FlowDownSync:t1"])
        }
    }

    // MARK: Migration Runs

    @Test
    func `a completed pull never runs again by itself and Migrate Data reruns it`() async throws {
        try await Self.withMigration { area, stateURL, makeOrchestrator in
            let cloud = try FakeCloud([Self.zone: Self.history(3)])
            let stageFolder = LegacyPullStage.folder(besideStateFile: stateURL)

            // Launch 1 is cut off after the first batch, launch 2 finishes and merges.
            cloud.state.withLock { $0.servesBeforeFailing = 1 }
            let first = try await makeOrchestrator(cloud, nil, nil).run()
            #expect(first.legacyPullDeferred)
            #expect(first.state.pendingLegacyCloudPull)
            #expect(!first.state.legacyPullCompletedOnce)
            #expect(FDConvStore.packages(root: area.conversationsURL).isEmpty)
            _ = cloud.takeRequests()
            cloud.state.withLock { $0.servesBeforeFailing = nil }

            let second = try await makeOrchestrator(cloud, nil, nil).run()
            #expect(cloud.takeRequests() == ["FlowDownSync:t1", "FlowDownSync:t2"])
            #expect(second.state.legacyPullCompletedOnce)
            #expect(second.state.legacyPullCompletedAtMs != nil)
            #expect(!second.state.pendingLegacyCloudPull)
            #expect(FDConvStore.packages(root: area.conversationsURL).count == 3)
            #expect(!FileManager.default.fileExists(atPath: stageFolder.path))

            // Later launches: no request, also with the pending flag a deferred rerun leaves behind.
            _ = try await makeOrchestrator(cloud, nil, nil).run()
            cloud.state.withLock { $0.servesBeforeFailing = 0 }
            let rerun = try await makeOrchestrator(cloud, nil, nil).run(configuration: .init(forceLegacyCloudPull: true))
            #expect(rerun.legacyPullDeferred)
            #expect(cloud.takeRequests() == ["FlowDownSync:nil"])
            cloud.state.withLock { $0.servesBeforeFailing = nil }
            let after = try await makeOrchestrator(cloud, nil, nil).run()
            #expect(after.state.legacyPullCompletedOnce)
            #expect(cloud.takeRequests().isEmpty)
            #expect(MigrationStateStore.read(from: stateURL).legacyPullSkippedLogLine.hasPrefix("[MigrationPull] skipped: already completed at 20"))

            // Migrate Data reads everything again.
            let manual = try await makeOrchestrator(cloud, nil, nil).run(configuration: .init(forceLegacyCloudPull: true))
            #expect(manual.legacyPullCompleted)
            #expect(!manual.state.pendingLegacyCloudPull)
            #expect(cloud.takeRequests() == ["FlowDownSync:nil", "FlowDownSync:t1", "FlowDownSync:t2"])
            #expect(FDConvStore.packages(root: area.conversationsURL).count == 3)
        }
    }

    @Test
    func `history that was read but not fully merged is merged next time without reading it again`() async throws {
        try await Self.withMigration { area, stateURL, makeOrchestrator in
            let cloud = try FakeCloud([Self.zone: Self.history(2)])
            let phases = OSAllocatedUnfairLock(initialState: [MigrationProgress.Phase]())
            let record: @Sendable (MigrationProgress) -> Void = { progress in phases.withLock { $0.append(progress.phase) } }

            struct Broken: Error {}
            let first = try await makeOrchestrator(cloud, record) { key in
                if key.id == Self.id(1) { throw Broken() }
            }.run()
            #expect(first.conversationsFailed == 1)
            #expect(!first.state.legacyPullCompletedOnce)
            #expect(first.state.pendingLegacyCloudPull)
            #expect(phases.withLock { $0.first } == .pullingLegacyCloud)
            #expect(phases.withLock { $0.dropFirst().first } == .smallFiles)
            _ = cloud.takeRequests()

            phases.withLock { $0 = [] }
            let second = try await makeOrchestrator(cloud, record, nil).run()
            #expect(cloud.takeRequests().isEmpty)
            #expect(second.state.legacyPullCompletedOnce)
            #expect(FDConvStore.packages(root: area.conversationsURL).count == 2)
            #expect(!phases.withLock { $0.contains(.pullingLegacyCloud) }, "nothing was read from iCloud")
            #expect(!FileManager.default.fileExists(atPath: LegacyPullStage.folder(besideStateFile: stateURL).path))
        }
    }

    private typealias MakeOrchestrator = (
        FakeCloud,
        (@Sendable (MigrationProgress) -> Void)?,
        (@Sendable (MigrationItemKey) throws -> Void)?,
    ) -> DataAreaMigrationOrchestrator

    private static func withMigration(_ body: (any DataArea, URL, MakeOrchestrator) async throws -> Void) async throws {
        let dbDir = FileManager.default.temporaryDirectory.appendingPathComponent("fd-pull-once-db-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dbDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dbDir) }
        try SQLiteTestSeeder(databaseDir: dbDir).checkpointAndClose()
        let reader = LegacySQLiteReader(databaseDir: dbDir)
        defer { reader.close() }
        let sandbox = try Sandbox("pull-once")
        defer { sandbox.finish() }
        let area = try sandbox.setup(sandbox.environment(iCloud: true, syncEnabled: true)).area
        let stateURL = MigrationStateStore.fileURL(for: area)
        let keychain = FakeKeychainBackend()
        try await body(area, stateURL) { cloud, onProgress, itemFailureHook in
            DataAreaMigrationOrchestrator(
                legacyReader: reader,
                area: area,
                migrationStateURL: stateURL,
                secretStore: SecretStore(backend: keychain),
                cloudPuller: RunnerPuller(cloud: cloud),
                onProgress: onProgress,
                itemFailureHook: itemFailureHook,
            )
        }
    }
}
