@testable import FlowDown
import Foundation
import os
@testable import Storage
import Testing

/// The number of records read from the previous (5.x) iCloud history while it is being read: it moves with every record,
/// goes on from what is saved, and never goes back.
@Suite(.serialized, .globalAppState)
struct LegacyPullCounterTests {
    private static let zone = "FlowDownSync"

    private final class Numbers: Sendable {
        private let list = OSAllocatedUnfairLock(initialState: [Int]())

        var all: [Int] { list.withLock { $0 } }
        func add(_ number: Int) { list.withLock { $0.append(number) } }
        func take() -> [Int] {
            list.withLock { numbers in
                defer { numbers = [] }
                return numbers
            }
        }
    }

    /// Batches that arrive record by record, like the ones of `CKFetchRecordZoneChangesOperation`.
    private struct Cloud: LegacyZoneFetching {
        enum Answer {
            case batch(records: Int, deletions: Int = 0)
            /// This many records arrive, then iCloud asks to wait and the batch is read again.
            case busy(after: Int)
            /// This many records arrive, then the connection is gone.
            case lost(after: Int)
            case expired
        }

        let answers: OSAllocatedUnfairLock<[Answer]>
        let onRecord: @Sendable () -> Void

        init(_ answers: [Answer], counter: LegacyPullCounter) {
            self.answers = OSAllocatedUnfairLock(initialState: answers)
            onRecord = { counter.recordArrived() }
        }

        func prepare(timeout _: TimeInterval) async throws -> String { "user-a" }

        func fetchBatch(zone _: String, token: Data?, policy _: LegacyPullTimeoutPolicy, startedAt _: Date) async -> LegacyZoneFetchOutcome {
            let (answer, isLast) = answers.withLock { ($0.removeFirst(), $0.isEmpty) }
            switch answer {
            case let .batch(records, deletions):
                (0 ..< records).forEach { _ in onRecord() }
                return .batch(
                    LegacyFetchedBatch(
                        records: (0 ..< records).map { _ in LegacyFetchedRecord(recordName: UUID().uuidString, payload: nil) },
                        deletedRecordNames: (0 ..< deletions).map { "gone-\($0)" },
                    ),
                    token: (token ?? Data()) + Data([1]), moreComing: !isLast, undelivered: [],
                )
            case let .busy(count):
                (0 ..< count).forEach { _ in onRecord() }
                return .busy(0)
            case let .lost(count):
                (0 ..< count).forEach { _ in onRecord() }
                return .failed("offline")
            case .expired:
                return .tokenExpired
            }
        }
    }

    private static func withFolder(_ body: (URL) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("fd-pull-count-\(UUID().uuidString)", isDirectory: true)
        defer { LegacyPullStage.discard(folder) }
        try await body(folder)
    }

    private static func read(_ answers: [Cloud.Answer], in folder: URL, numbers: Numbers) async {
        let counter = LegacyPullCounter(interval: 0) { numbers.add($0) }
        _ = await LegacyPullRunner(
            zoneNames: [zone], fetcher: Cloud(answers, counter: counter), policy: .init(inactivityTimeout: 60),
            stageFolder: folder, counter: counter,
        ).run()
    }

    @Test
    func `every record moves the number, deletions do not`() async throws {
        try await Self.withFolder { folder in
            let numbers = Numbers()
            await Self.read([.batch(records: 3, deletions: 5), .batch(records: 0, deletions: 4), .batch(records: 2)], in: folder, numbers: numbers)
            #expect(numbers.all == [1, 2, 3, 4, 5])
        }
    }

    @Test
    func `a batch that is read again does not move the number back`() async throws {
        try await Self.withFolder { folder in
            let numbers = Numbers()
            await Self.read([.batch(records: 2), .busy(after: 3), .batch(records: 4)], in: folder, numbers: numbers)
            #expect(numbers.all == [1, 2, 3, 4, 5, 6])
        }
    }

    @Test
    func `a zone that is read from its beginning does not move the number back`() async throws {
        try await Self.withFolder { folder in
            let numbers = Numbers()
            await Self.read([.batch(records: 3), .expired, .batch(records: 2), .batch(records: 3)], in: folder, numbers: numbers)
            #expect(numbers.all == [1, 2, 3, 4, 5])
        }
    }

    @Test
    func `reading that goes on starts from what is saved`() async throws {
        try await Self.withFolder { folder in
            let numbers = Numbers()
            await Self.read([.batch(records: 4), .lost(after: 2)], in: folder, numbers: numbers)
            #expect(numbers.take() == [1, 2, 3, 4, 5, 6])

            // The two of the batch that was lost are read again.
            await Self.read([.batch(records: 3)], in: folder, numbers: numbers)
            #expect(numbers.all == [4, 5, 6, 7])
        }
    }

    @Test
    func `many records at once are reported together, the last one always`() async {
        let numbers = Numbers()
        let counter = LegacyPullCounter(interval: 600) { numbers.add($0) }
        counter.batchBegins(saved: 100)
        (0 ..< 50).forEach { _ in counter.recordArrived() }
        #expect(numbers.all == [100])
        counter.end(saved: 150)
        #expect(numbers.all == [100, 150])
        counter.recordArrived()
        #expect(numbers.all == [100, 150])
    }

    @Test
    func `the number that was held back follows by itself`() async {
        let (stream, continuation) = AsyncStream.makeStream(of: Int.self)
        let counter = LegacyPullCounter(interval: 0.05) { continuation.yield($0) }
        (0 ..< 7).forEach { _ in counter.recordArrived() }
        var numbers: [Int] = []
        for await number in stream {
            numbers.append(number)
            if number == 7 { break }
        }
        #expect(numbers == [1, 7])
    }

    // MARK: Where It Is Shown

    private struct CountingPuller: LegacyCloudKitPulling {
        func pull(sinceChangeToken _: Data?, force _: Bool, timeout _: TimeInterval) async -> LegacyCloudKitPullResult { .skipped }

        func pull(_ request: LegacyPullRequest) async -> LegacyCloudKitPullResult {
            request.onRecordsRead(40)
            request.onFetching(true)
            request.onRecordsRead(41)
            request.onFetching(false)
            return .deferred("offline")
        }
    }

    @Test
    func `the migration reports the number while it reads, never zero in between`() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("fd-pull-count-db-\(UUID().uuidString)", isDirectory: true)
        let reader = LegacySQLiteReader(databaseDir: folder)
        defer { reader.close() }
        let sandbox = try DataAreaSandbox("pull-count")
        defer { sandbox.finish() }
        let area = try sandbox.setup(sandbox.environment(iCloud: true, syncEnabled: true)).area
        let numbers = Numbers()
        _ = try await DataAreaMigrationOrchestrator(
            legacyReader: reader, area: area, migrationStateURL: MigrationStateStore.fileURL(for: area),
            secretStore: SecretStore(backend: FakeKeychainBackend()), cloudPuller: CountingPuller(),
            onProgress: { progress in
                guard progress.phase == .pullingLegacyCloud else { return }
                numbers.add(progress.completed)
                #expect(progress.total == 0)
            },
        ).run()
        #expect(numbers.all == [40, 40, 41])
    }

    @Test
    func `the Data page says how many, the sidebar does not`() throws {
        func sentence(_ count: Int) -> String {
            DataSyncFooterModel.statusSentence(
                migration: MigrationProgress(phase: .pullingLegacyCloud, completed: count), status: .synced, transfer: .idle,
            )
        }
        #expect(sentence(3335) == String(format: String(localized: "Reading previous iCloud history, %lld items so far."), 3335))
        #expect(sentence(1) == String(localized: "Reading previous iCloud history, 1 item so far."))
        #expect(sentence(0) == String(localized: "\(String(localized: "Reading previous iCloud history"))."))
        let row = try #require(SidebarSyncStatusModel.display(for: SidebarSyncStatusInput(
            migration: MigrationProgress(phase: .pullingLegacyCloud, completed: 3335),
        )))
        #expect(row.text == String(localized: "Reading previous iCloud history"))
        #expect(row.progress == nil)
    }
}
