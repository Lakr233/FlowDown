import CloudKit
import Combine
@preconcurrency @testable import FlowDown
import Foundation
import os
@testable import Storage
import Testing

/// Records of the old iCloud history that hold nothing (5.x saves one when it cannot encode what it is for), and those whose
/// content is there but cannot be used: only the second kind keeps "Delete Old Data" away.
@Suite(.serialized, .globalAppState)
struct EmptyOldRecordTests {
    private static let zone = "FlowDownSync"
    private static let recordName = "CEE2E7A5-0000-4000-8000-000000000000:\(ModelContextServer.tableName)"
    private static let otherRecordName = "CEE2E7A5-0000-4000-8000-000000000001:\(ModelContextServer.tableName)"

    /// One batch, read to its end; counts how often it was read.
    private final class Cloud: LegacyZoneFetching, LegacyCloudKitPulling {
        private struct State {
            var records: [LegacyFetchedRecord]
            var undelivered: [String] = []
            var reads = 0
        }

        private let state: OSAllocatedUnfairLock<State>

        init(_ records: [LegacyFetchedRecord], undelivered: [String] = []) {
            state = OSAllocatedUnfairLock(initialState: State(records: records, undelivered: undelivered))
        }

        var reads: Int { state.withLock { $0.reads } }

        func prepare(timeout _: TimeInterval) async throws -> String { "user-a" }

        func fetchBatch(zone _: String, token _: Data?, policy _: LegacyPullTimeoutPolicy, startedAt _: Date) async -> LegacyZoneFetchOutcome {
            state.withLock { state in
                state.reads += 1
                return .batch(LegacyFetchedBatch(records: state.records), token: Data("t1".utf8), moreComing: false, undelivered: state.undelivered)
            }
        }

        func pull(sinceChangeToken _: Data?, force _: Bool, timeout _: TimeInterval) async -> LegacyCloudKitPullResult { .deferred("not used") }

        func pull(_ request: LegacyPullRequest) async -> LegacyCloudKitPullResult {
            await LegacyPullRunner(
                zoneNames: [EmptyOldRecordTests.zone],
                fetcher: self,
                policy: LegacyPullTimeoutPolicy(inactivityTimeout: request.timeout),
                stageFolder: request.stageFolder,
                force: request.force,
                completedAccounts: request.completedAccounts,
                onFetching: request.onFetching,
            ).run()
        }
    }

    private static let empty = LegacyFetchedRecord(recordName: recordName, payload: nil, lastModifiedMs: 1000)
    private static let undecodable = LegacyFetchedRecord(recordName: otherRecordName, payload: Data("not a payload".utf8), lastModifiedMs: 1000)

    @MainActor
    private static func canDelete() -> Bool {
        guard let neverDeleted = UserDefaults(suiteName: "EmptyOldRecordTests") else { return false }
        return LegacyDataCleanup.canDelete(
            DataAreaMigrationCoordinator.shared.uiSnapshot.value,
            persisted: .live,
            hasLegacyDatabase: true,
            defaults: neverDeleted,
        )
    }

    // MARK: Whether The Old Data May Be Deleted

    @Test @MainActor
    func `a record without any content does not keep Delete Old Data away`() async throws {
        let cloud = Cloud([Self.empty])
        try await SyncedDevice.with("record-empty", puller: cloud, oldDatabase: OldAppData.seed) { device in
            let area = try await device.launch()
            let state = MigrationStateStore.read(from: MigrationStateStore.fileURL(for: area))
            try #require(state.legacyPullCompletedOnce && cloud.reads == 1)
            #expect(state.legacyPullSkippedRecords == nil)
            #expect(Self.canDelete())
            try await DataAreaMigrationCoordinator.shared.moveOldDataBeforeDeletion()
        }
    }

    @Test @MainActor
    func `a record with content that cannot be decoded keeps Delete Old Data away`() async throws {
        let cloud = Cloud([Self.empty, Self.undecodable])
        try await SyncedDevice.with("record-undecodable", puller: cloud, oldDatabase: OldAppData.seed) { device in
            let area = try await device.launch()
            let state = MigrationStateStore.read(from: MigrationStateStore.fileURL(for: area))
            try #require(state.legacyPullCompletedOnce)
            #expect(state.legacyPullSkippedRecords == 1)
            #expect(!Self.canDelete())
            await #expect(throws: LegacyDataCleanupError.migrationNotFinished) {
                try await DataAreaMigrationCoordinator.shared.moveOldDataBeforeDeletion()
            }
        }
    }

    // MARK: A Count From Before

    @Test @MainActor
    func `an empty record counted before is taken back by the next Migrate Data, and no launch reads for it`() async throws {
        let cloud = Cloud([Self.empty])
        try await SyncedDevice.with("record-counted", puller: cloud, oldDatabase: OldAppData.seed) { device in
            let area = try await device.launch()
            let stateURL = MigrationStateStore.fileURL(for: area)
            // As build 706 left it.
            try MigrationStateStore.update(at: stateURL) { $0.legacyPullSkippedRecords = 1 }

            let readsBefore = cloud.reads
            await device.startAgain()
            await device.startAgain()
            #expect(cloud.reads == readsBefore)
            #expect(!Self.canDelete(), "until it was read again, it may be one that cannot be decoded")

            let outcome = try await DataAreaMigrationCoordinator.shared.reimportFromPreviousICloud()
            await device.settle()
            #expect(outcome.isEverythingMoved)
            #expect(MigrationStateStore.read(from: stateURL).legacyPullSkippedRecords == nil)
            #expect(Self.canDelete())
        }
    }

    // MARK: Decoding

    @Test
    func `only a record without payload and asset counts as nothing`() throws {
        let gone = FileManager.default.temporaryDirectory.appendingPathComponent("not-delivered-\(UUID().uuidString)")
        let unreadable = LegacyCloudKitTestRecord.serverRecord(recordName: Self.recordName, payload: nil, modifiedMilliseconds: 1000)
        unreadable[.payloadAsset] = CKAsset(fileURL: gone)
        let empty = LegacyCloudKitTestRecord.serverRecord(recordName: Self.recordName, payload: nil, modifiedMilliseconds: 1000)

        #expect(LegacyCloudKitRecordDecoder.decode(records: [empty]).skippedRecordCount == 0)
        #expect(LegacyCloudKitRecordDecoder.decode(records: [unreadable]).skippedRecordCount == 1)
        #expect(try LegacyCloudKitRecordDecoder.decode(fetched: [Self.empty]).skippedRecordCount == 0)
        #expect(try LegacyCloudKitRecordDecoder.decode(fetched: [Self.undecodable]).skippedRecordCount == 1)
    }

    @Test
    func `an asset iCloud did not deliver still counts`() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("fd-empty-record-\(UUID().uuidString)", isDirectory: true)
        defer { LegacyPullStage.discard(folder) }
        let cloud = Cloud([Self.empty], undelivered: ["asset:\(Attachment.tableName)"])
        var result = LegacyCloudKitPullResult.skipped
        for _ in 1 ... LegacyPullRunner.maxIncompleteAttempts {
            result = await cloud.pull(LegacyPullRequest(stageFolder: folder))
        }
        guard case let .completed(delta) = result else {
            Issue.record("not read to the end: \(result)")
            return
        }
        #expect(delta.skippedRecordCount == 1)
    }
}
