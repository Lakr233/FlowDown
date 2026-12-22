import CryptoKit
import Foundation
import os
@testable import Storage
import Testing

/// Legacy (5.x) iCloud history that finishes pulling AFTER the conversations were migrated (6.0.0 builds 691/692):
/// 1. Conversations migrated first from local `Objects.db` (pull deferred), the pull completing on a later run: the
///    pulled conversations, follow-up messages, and deletions are migrated by that run, the pull ends BEFORE the
///    conversation step starts, and nothing is duplicated.
/// 2. The catch-up is idempotent: running it again with the same pulled data changes no byte, duplicates nothing, and
///    never resurrects a deleted conversation; once it succeeded, later launches do not pull again.
/// 3. A pulled row whose creation time names a different package path updates the package migrated earlier in place.
/// 4. The pull gives up only after inactivity (or the overall ceiling), never in the middle of a large transfer.
/// `Objects.db` stays byte-for-byte untouched throughout. Every data-area test ends with `DataAreaSandbox.finish`.
@Suite(.serialized, .globalAppState)
struct LegacyPullCatchUpTests {
    typealias Sandbox = DataAreaSandbox
    typealias F = DataAreaFixtures

    private static let baseDate = Date(timeIntervalSince1970: 1_766_000_000)

    private static let convA = "a0a0a0a0-0000-4000-8000-00000000000a"
    private static let convB = "b0b0b0b0-0000-4000-8000-00000000000b"
    private static let convR = "c0c0c0c0-0000-4000-8000-00000000000c"
    private static let msgA1 = "a1a1a1a1-0000-4000-8000-0000000000a1"
    private static let msgA2Remote = "a2a2a2a2-0000-4000-8000-0000000000a2"
    private static let msgB1 = "b1b1b1b1-0000-4000-8000-0000000000b1"
    private static let msgR1 = "c1c1c1c1-0000-4000-8000-0000000000c1"

    private final class SwitchablePuller: LegacyCloudKitPulling, @unchecked Sendable {
        private let state = OSAllocatedUnfairLock(initialState: (online: false, calls: 0))
        let delta: LegacyPullDelta

        init(delta: LegacyPullDelta) {
            self.delta = delta
        }

        var callCount: Int { state.withLock { $0.calls } }
        func setOnline(_ online: Bool) { state.withLock { $0.online = online } }

        func pull(sinceChangeToken _: Data?, force _: Bool, timeout _: TimeInterval) async -> LegacyCloudKitPullResult {
            let online = state.withLock { s -> Bool in
                s.calls += 1
                return s.online
            }
            return online ? .completed(delta) : .deferred("offline")
        }
    }

    private static func digests(of dir: URL) -> [String: String] {
        var result: [String: String] = [:]
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        for name in names {
            if let data = try? Data(contentsOf: dir.appendingPathComponent(name)) {
                result[name] = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            }
        }
        return result
    }

    private static func seedLocal(_ seeder: SQLiteTestSeeder) throws {
        try seeder.conversationMake {
            $0.update(\.objectId, to: convA)
            $0.update(\.title, to: "Local Chat A")
            $0.update(\.creation, to: baseDate.addingTimeInterval(100))
            $0.update(\.modified, to: baseDate.addingTimeInterval(110))
            $0.update(\.shouldAutoRename, to: false)
        }
        try seeder.makeMessage(with: convA) {
            $0.update(\.objectId, to: msgA1)
            $0.update(\.role, to: .user)
            $0.update(\.document, to: "Local question in A")
            $0.update(\.creation, to: baseDate.addingTimeInterval(105))
            $0.update(\.modified, to: baseDate.addingTimeInterval(105))
        }
        try seeder.conversationMake {
            $0.update(\.objectId, to: convB)
            $0.update(\.title, to: "Local Chat B")
            $0.update(\.creation, to: baseDate.addingTimeInterval(200))
            $0.update(\.modified, to: baseDate.addingTimeInterval(210))
            $0.update(\.shouldAutoRename, to: false)
        }
        try seeder.makeMessage(with: convB) {
            $0.update(\.objectId, to: msgB1)
            $0.update(\.role, to: .user)
            $0.update(\.document, to: "Local question in B")
            $0.update(\.creation, to: baseDate.addingTimeInterval(205))
            $0.update(\.modified, to: baseDate.addingTimeInterval(205))
        }
    }

    /// What another 5.x device had synced: a conversation this device never had (R), a follow-up message in A, and the
    /// deletion of B.
    private static func pulledDelta() -> LegacyPullDelta {
        var delta = LegacyPullDelta()
        delta.conversations = [
            LegacyConversationRow(
                objectId: convR,
                title: "Previous iCloud Chat R",
                creation: baseDate.addingTimeInterval(300),
                shouldAutoRename: false,
                modified: baseDate.addingTimeInterval(320),
            ),
        ]
        delta.messages = [
            LegacyPulledMessage(conversationId: convR, row: LegacyMessageRow(
                objectId: msgR1,
                creation: baseDate.addingTimeInterval(310),
                modified: baseDate.addingTimeInterval(310),
                role: Message.Role.user.rawValue,
                document: "Question asked on another device",
            )),
            LegacyPulledMessage(conversationId: convA, row: LegacyMessageRow(
                objectId: msgA2Remote,
                creation: baseDate.addingTimeInterval(400),
                modified: baseDate.addingTimeInterval(400),
                role: Message.Role.assistant.rawValue,
                document: "Reply that arrived through iCloud",
            )),
        ]
        delta.deletedRecordKeys = [LegacyDeletedRecordKey(tableName: Conversation.tableName, objectId: convB)]
        delta.nextChangeToken = Data("legacy-token-1".utf8)
        return delta
    }

    /// Lowercased conversation id -> number of downloaded packages holding it.
    private static func packageCounts(in area: any DataArea) -> [String: Int] {
        var counts: [String: Int] = [:]
        for package in FDConvStore.packages(root: area.conversationsURL) {
            if let id = FDConvStore.conversationId(ofPackage: package) {
                counts[id, default: 0] += 1
            }
        }
        return counts
    }

    private static func recordIds(conversation id: String, creation: Date, in area: any DataArea) throws -> Set<String> {
        let package = ConversationPackage.packageURL(
            root: area.conversationsURL,
            conversationId: id,
            creationMilliseconds: ConversationTimestamp.milliseconds(of: creation),
        )
        let contents = ConversationFileContents.parse(try Data(contentsOf: ConversationPackage.jsonlURL(package: package)))
        return Set(contents.lines.compactMap(\.id))
    }

    // MARK: 1 + 2. Conversations First, Legacy History Afterwards, Then Catch-Up Again

    @Test
    func `conversations migrated first and legacy history pulled afterwards are merged in order, idempotently, honoring deletions`() async throws {
        let dbDir = FileManager.default.temporaryDirectory.appendingPathComponent("fd-legacy-catchup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dbDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dbDir) }
        let seeder = try SQLiteTestSeeder(databaseDir: dbDir)
        try Self.seedLocal(seeder)
        try seeder.checkpointAndClose()
        let reader = LegacySQLiteReader(databaseDir: dbDir)
        defer { reader.close() }
        let dbBefore = Self.digests(of: dbDir)

        let sandbox = try Sandbox("legacy-catchup")
        defer { sandbox.finish() }
        let area = try sandbox.setup(sandbox.environment(iCloud: true, syncEnabled: true)).area
        let stateURL = MigrationStateStore.fileURL(for: area)
        let puller = SwitchablePuller(delta: Self.pulledDelta())
        let keychain = FakeKeychainBackend()

        // Ordered log of what each run reports: pull outcome, then conversation progress.
        let events = OSAllocatedUnfairLock(initialState: [String]())
        @Sendable func log(_ event: String) { events.withLock { $0.append(event) } }
        func logged() -> [String] { events.withLock { $0 } }
        func makeOrchestrator() -> DataAreaMigrationOrchestrator {
            DataAreaMigrationOrchestrator(
                legacyReader: reader,
                area: area,
                migrationStateURL: stateURL,
                secretStore: SecretStore(backend: keychain),
                cloudPuller: puller,
                onProgress: { progress in
                    switch progress.phase {
                    case .pullingLegacyCloud: log("pulling")
                    case .conversations: log("conversations")
                    default: break
                    }
                },
                onLegacyPullEnded: { outcome in
                    switch outcome {
                    case let .completed(touched): log("pull-completed:\(touched)")
                    case .deferred: log("pull-deferred")
                    case .skipped: log("pull-skipped")
                    }
                },
            )
        }
        var config = DataAreaMigrationOrchestrator.Configuration()
        config.skipLegacyCloudPull = false

        // Run 1 (6.0.0 691/692 situation): iCloud does not answer, conversations migrate from local Objects.db.
        let run1 = try await makeOrchestrator().run(configuration: config)
        #expect(run1.legacyPullDeferred)
        #expect(!run1.legacyPullCompleted)
        #expect(run1.state.conversationsCompleted)
        #expect(run1.state.pendingLegacyCloudPull)
        #expect(!run1.state.legacyPullCompletedOnce)
        #expect(Self.packageCounts(in: area) == [Self.convA: 1, Self.convB: 1])
        #expect(logged().first == "pulling")
        #expect(logged().contains("pull-deferred"))
        #expect(MigrationStateStore.read(from: stateURL).pendingLegacyCloudPull)

        // The catch-up is due: conversations are done, the previous iCloud history is not.
        let afterRun1 = MigrationStateStore.read(from: stateURL)
        #expect(afterRun1.conversationsCompleted && afterRun1.pendingLegacyCloudPull)

        // Run 2 (next launch, online): the pull finishes AFTER the conversations were migrated.
        events.withLock { $0.removeAll() }
        puller.setOnline(true)
        let run2 = try await makeOrchestrator().run(configuration: config)
        #expect(run2.legacyPullCompleted)
        #expect(!run2.legacyPullDeferred)
        #expect(!run2.stoppedEarly)
        #expect(run2.state.failedItems.isEmpty)
        #expect(!run2.state.pendingLegacyCloudPull)
        #expect(run2.state.legacyPullCompletedOnce)
        #expect(run2.state.legacyPullChangeToken == Data("legacy-token-1".utf8))

        // Order: the pull ends before the conversation step starts.
        let log2 = logged()
        let pullEnd = try #require(log2.firstIndex { $0.hasPrefix("pull-completed") })
        let firstConversation = try #require(log2.firstIndex(of: "conversations"))
        #expect(log2.first == "pulling")
        #expect(pullEnd < firstConversation)
        #expect(log2[pullEnd] == "pull-completed:3")

        // Pulled conversation R arrived, A got the follow-up, B's deletion is honored (package gone, marker present).
        #expect(Self.packageCounts(in: area) == [Self.convA: 1, Self.convR: 1])
        let aRecords = try Self.recordIds(conversation: Self.convA, creation: Self.baseDate.addingTimeInterval(100), in: area)
        #expect(aRecords.contains(Self.msgA1))
        #expect(aRecords.contains(Self.msgA2Remote))
        let rRecords = try Self.recordIds(conversation: Self.convR, creation: Self.baseDate.addingTimeInterval(300), in: area)
        #expect(rRecords.contains(Self.msgR1))
        let bMarker = ConversationDeletion.markerURL(root: area.conversationsURL, conversationId: Self.convB)
        #expect(F.exists(bMarker))
        let bPackage = ConversationPackage.packageURL(
            root: area.conversationsURL,
            conversationId: Self.convB,
            creationMilliseconds: ConversationTimestamp.milliseconds(of: Self.baseDate.addingTimeInterval(200)),
        )
        #expect(!F.exists(bPackage))
        let afterCatchUp = Sandbox.snapshot(of: area.rootURL)

        // Run 3: the catch-up runs AGAIN with the same pulled data (for example after a crash before the final
        // checkpoint): zero byte changes, zero duplicates, B stays deleted.
        try MigrationStateStore.update(at: stateURL) {
            $0.pendingLegacyCloudPull = true
            $0.legacyPullCompletedOnce = false
        }
        let run3 = try await makeOrchestrator().run(configuration: config)
        #expect(run3.legacyPullCompleted)
        #expect(run3.state.failedItems.isEmpty)
        #expect(!run3.state.pendingLegacyCloudPull)
        #expect(Self.packageCounts(in: area) == [Self.convA: 1, Self.convR: 1])
        #expect(F.exists(bMarker))
        #expect(!F.exists(bPackage))
        #expect(Sandbox.snapshot(of: area.rootURL) == afterCatchUp)

        // Run 4: once the history is merged, later launches do not pull or rewrite anything.
        let callsBefore = puller.callCount
        let run4 = try await makeOrchestrator().run(configuration: config)
        #expect(puller.callCount == callsBefore)
        #expect(!run4.legacyPullCompleted)
        #expect(Sandbox.snapshot(of: area.rootURL) == afterCatchUp)

        // Strictly read-only towards the legacy database.
        #expect(Self.digests(of: dbDir) == dbBefore)
    }

    // MARK: 3. Pulled Row With Another Creation Time Updates The Existing Package

    @Test
    func `pulled conversation whose creation time differs updates the package migrated earlier instead of duplicating it`() async throws {
        let dbDir = FileManager.default.temporaryDirectory.appendingPathComponent("fd-legacy-creation-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dbDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dbDir) }
        let seeder = try SQLiteTestSeeder(databaseDir: dbDir)
        try Self.seedLocal(seeder)
        try seeder.checkpointAndClose()
        let reader = LegacySQLiteReader(databaseDir: dbDir)
        defer { reader.close() }
        let dbBefore = Self.digests(of: dbDir)

        let sandbox = try Sandbox("legacy-creation")
        defer { sandbox.finish() }
        let area = try sandbox.setup(sandbox.environment(iCloud: true, syncEnabled: true)).area
        let stateURL = MigrationStateStore.fileURL(for: area)

        // The pulled copy of A carries a creation time 3 s off (it names a different package path) and newer content.
        var delta = LegacyPullDelta()
        delta.conversations = [
            LegacyConversationRow(
                objectId: Self.convA,
                title: "Local Chat A",
                creation: Self.baseDate.addingTimeInterval(103),
                shouldAutoRename: false,
                modified: Self.baseDate.addingTimeInterval(500),
            ),
        ]
        delta.messages = [
            LegacyPulledMessage(conversationId: Self.convA, row: LegacyMessageRow(
                objectId: Self.msgA2Remote,
                creation: Self.baseDate.addingTimeInterval(400),
                modified: Self.baseDate.addingTimeInterval(400),
                role: Message.Role.assistant.rawValue,
                document: "Reply that arrived through iCloud",
            )),
        ]
        let puller = SwitchablePuller(delta: delta)
        var config = DataAreaMigrationOrchestrator.Configuration()
        config.skipLegacyCloudPull = false

        let run1 = try await DataAreaMigrationOrchestrator(
            legacyReader: reader, area: area, migrationStateURL: stateURL,
            secretStore: SecretStore(backend: FakeKeychainBackend()), cloudPuller: puller,
        ).run(configuration: config)
        #expect(run1.state.pendingLegacyCloudPull)
        #expect(Self.packageCounts(in: area)[Self.convA] == 1)

        puller.setOnline(true)
        for _ in 0 ..< 2 {
            try MigrationStateStore.update(at: stateURL) {
                $0.pendingLegacyCloudPull = true
                $0.legacyPullCompletedOnce = false
            }
            _ = try await DataAreaMigrationOrchestrator(
                legacyReader: reader, area: area, migrationStateURL: stateURL,
                secretStore: SecretStore(backend: FakeKeychainBackend()), cloudPuller: puller,
            ).run(configuration: config)
            #expect(Self.packageCounts(in: area)[Self.convA] == 1)
        }
        let original = ConversationPackage.packageURL(
            root: area.conversationsURL,
            conversationId: Self.convA,
            creationMilliseconds: ConversationTimestamp.milliseconds(of: Self.baseDate.addingTimeInterval(100)),
        )
        let shifted = ConversationPackage.packageURL(
            root: area.conversationsURL,
            conversationId: Self.convA,
            creationMilliseconds: ConversationTimestamp.milliseconds(of: Self.baseDate.addingTimeInterval(103)),
        )
        #expect(F.exists(original))
        #expect(!F.exists(shifted))
        #expect(Self.digests(of: dbDir) == dbBefore)
    }

    // MARK: 4. Inactivity Timeout Policy

    @Test
    func `legacy pull gives up only after inactivity or the overall ceiling`() {
        let policy = LegacyPullTimeoutPolicy(inactivityTimeout: 60, maximumDuration: 1800)
        let start = Date(timeIntervalSince1970: 1_000_000)
        // A large history still streaming in after 10 minutes keeps going.
        #expect(!policy.shouldGiveUp(startedAt: start, lastActivity: start.addingTimeInterval(590), now: start.addingTimeInterval(600)))
        // No progress for 60 s: deferred.
        #expect(policy.shouldGiveUp(startedAt: start, lastActivity: start.addingTimeInterval(540), now: start.addingTimeInterval(600)))
        // Overall ceiling even while progressing.
        #expect(policy.shouldGiveUp(startedAt: start, lastActivity: start.addingTimeInterval(1799), now: start.addingTimeInterval(1800)))
        // Check interval stays within 50 ms ... 1 s.
        let interval = policy.nextCheckInterval(startedAt: start, lastActivity: start, now: start.addingTimeInterval(1))
        #expect(interval <= 1 && interval >= 0.05)
        // Degenerate inputs are clamped.
        let tiny = LegacyPullTimeoutPolicy(inactivityTimeout: 0, maximumDuration: 0)
        #expect(tiny.inactivityTimeout == 1)
        #expect(tiny.maximumDuration == 1)
    }
}
