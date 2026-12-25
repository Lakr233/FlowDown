@preconcurrency @testable import FlowDown
import Foundation
import os
@testable import Storage
import Testing

/// The lines of the log that say how long each step of moving old conversations took.
@Suite(.serialized, .globalAppState)
struct MigrationTimesTests {
    typealias Step = MigrationTimes.Step

    // MARK: Sums

    @Test
    func `a line comes after every 20 conversations and at the end, with the sum of each step`() throws {
        let lines = Lines()
        let times = MigrationTimes(isAfterPull: false) { lines.add($0) }
        for number in 1 ... 45 {
            // An own amount for each step, so that no two are mixed up.
            for (index, step) in Step.allCases.enumerated() { times.add(step, .milliseconds(index + 1)) }
            // Ones with nothing to do do not bring a line nearer.
            if number.isMultiple(of: 5) { times.conversationEnded(isSkipped: true) }
            times.conversationEnded(isSkipped: false)
            #expect(lines.all.count == number / 20)
        }
        times.ended()

        let all = lines.all
        try #require(all.count == 3)
        #expect(all.allSatisfy { $0.hasPrefix("[Migration] times pass=device ") })
        #expect(all.map { $0.contains(" end ") } == [false, false, true])
        for (line, count) in zip(all, [20, 20, 45]) {
            #expect(Self.value("conversations", in: line) == count)
            #expect(Self.value("skipped", in: line) == count / 5)
            for (index, step) in Step.allCases.enumerated() { #expect(Self.value(step.rawValue, in: line) == (index + 1) * count, "\(step)") }
        }
    }

    /// Stopped in a pause, or in the middle of the second one.
    @Test
    func `what came after the last conversation is in the time of the whole pass, too`() throws {
        let lines = Lines()
        let times = MigrationTimes(isAfterPull: false) { lines.add($0) }
        MigrationTimes.time(.write, in: times) { Thread.sleep(forTimeInterval: 0.05) }
        times.conversationEnded(isSkipped: false)
        MigrationTimes.time(.pause, in: times) { Thread.sleep(forTimeInterval: 0.2) }
        MigrationTimes.time(.read, in: times) { Thread.sleep(forTimeInterval: 0.1) }
        times.ended()

        let line = try #require(lines.all.first)
        #expect(Self.value("conversations", in: line) == 1)
        let sum = Step.allCases.map { Self.value($0.rawValue, in: line) }.reduce(0, +)
        // Each is rounded by itself.
        #expect(sum >= 349 && sum <= Self.value("ms", in: line) + Step.allCases.count, "\(line)")
    }

    @Test
    func `a pass with no conversation has no line`() {
        let lines = Lines()
        MigrationTimes(isAfterPull: true) { lines.add($0) }.ended()
        #expect(lines.all.isEmpty)
    }

    @Test
    func `what a step waited for is counted as waiting, not as the step`() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("migration-times-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let seeder = try SQLiteTestSeeder(databaseDir: folder)
        try seeder.checkpointAndClose()
        let reader = seeder.makeReader()
        defer { reader.close() }

        let lines = Lines()
        let times = MigrationTimes(isAfterPull: true) { lines.add($0) }
        // The list reads the old database.
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                _ = try? reader.withConnection { _, _, _ in
                    continuation.resume()
                    Thread.sleep(forTimeInterval: 0.3)
                }
            }
        }
        try await MigrationTimes.$current.withValue(times) {
            _ = try MigrationTimes.time(.read) { try reader.legacyAllConversationSummaries() }
            MigrationTimes.time(.write) {
                let waited = MigrationTimes.wait(for: .files)
                Thread.sleep(forTimeInterval: 0.3)
                waited?()
                Thread.sleep(forTimeInterval: 0.1)
            }
            // On the queue of a conversation, which is busy with something else.
            let queue = DataAreaQueue.conversation(UUID().uuidString)
            queue.enqueue { Thread.sleep(forTimeInterval: 0.2) }
            try await queue.perform { MigrationTimes.time(.check) { Thread.sleep(forTimeInterval: 0.1) } }
        }
        times.conversationEnded(isSkipped: false)
        times.ended()

        let line = try #require(lines.all.first)
        #expect(line.hasPrefix("[Migration] times pass=icloud end "))
        let (write, files) = (Self.value("write", in: line), Self.value("files", in: line))
        let (check, queue) = (Self.value("check", in: line), Self.value("queue", in: line))
        let (read, lock) = (Self.value("read", in: line), Self.value("lock", in: line))
        #expect(lock >= 200 && files >= 300 && write >= 100 && queue >= 150 && check >= 100, "\(line)")
        #expect(read + lock + files + write + queue + check <= Self.value("ms", in: line) + 6)
        #expect(MigrationTimes.current == nil && MigrationTimes.wait(for: .files) == nil)
    }

    // MARK: The Shared Log

    /// Twenty-one conversations of this device, then two of another one.
    @Test @MainActor
    func `the log a person can share tells of both passes, and nothing of the conversations`() async throws {
        let mark = "test \(UUID().uuidString)"
        Logger.app.infoFile(mark)
        try await SyncedDevice.with(
            "migration-times", puller: TwoElsewhere(), oldDatabase: { try ManyOldConversations.seed(21, messages: 2, into: $0) },
        ) { device in
            let area = try await device.launch()
            #expect(device.conversationIds(in: area).count == 23)
        }
        LogStore.shared.flush()
        let log = String(decoding: LogStore.shared.readRecent(), as: UTF8.self).components(separatedBy: "\n").drop { !$0.hasSuffix(mark) }
        let lines = log.filter { $0.contains("[INFO] [Database] [Migration] times ") }
        let device = lines.filter { $0.contains("pass=device") }, icloud = lines.filter { $0.contains("pass=icloud") }
        print(lines.joined(separator: "\n"))

        #expect(device.map { Self.value("conversations", in: $0) } == [20, 21])
        #expect(device.map { $0.contains(" end ") } == [false, true])
        #expect(icloud.map { Self.value("conversations", in: $0) } == [2])
        #expect(icloud.allSatisfy { $0.contains(" end ") })
        let total = try #require(device.last)
        let besides: Set<Step> = [.index]
        let sum = Step.allCases.filter { !besides.contains($0) }.map { Self.value($0.rawValue, in: total) }.reduce(0, +)
        // Each is rounded by itself.
        #expect(sum <= Self.value("ms", in: total) + Step.allCases.count)
        #expect(Self.value("ms", in: total) > 0 && Self.value("write", in: total) > 0 && Self.value("index", in: total) > 0)
        #expect(!lines.contains { $0.contains("conversation ") || $0.contains("Elsewhere") || $0.contains("7a0000") || $0.contains("e0e0") })
    }

    private struct TwoElsewhere: LegacyCloudKitPulling {
        func pull(sinceChangeToken _: Data?, force _: Bool, timeout _: TimeInterval) async -> LegacyCloudKitPullResult {
            var delta = LegacyPullDelta()
            for number in 1 ... 2 {
                let id = "e0e0e0e0-0000-4000-8000-00000000000\(number)"
                let date = OldAppData.date.addingTimeInterval(Double(number) * 1000)
                delta.conversations.append(LegacyConversationRow(
                    objectId: id, title: "Elsewhere \(number)", creation: date, shouldAutoRename: false, modified: date,
                ))
                delta.messages.append(LegacyPulledMessage(conversationId: id, row: LegacyMessageRow(
                    objectId: "e0e0e0e0-0000-4000-8000-0000000000a\(number)", creation: date, modified: date,
                    role: Message.Role.user.rawValue, document: "Hello",
                )))
            }
            delta.nextChangeToken = Data("elsewhere".utf8)
            return .completed(delta)
        }
    }

    private final class Lines: Sendable {
        private let lines = OSAllocatedUnfairLock(initialState: [String]())
        var all: [String] { lines.withLock { $0 } }
        func add(_ line: String) { lines.withLock { $0.append(line) } }
    }

    /// -1 when it is not there.
    private static func value(_ name: String, in line: String) -> Int {
        line.split(separator: " ").first { $0.hasPrefix("\(name)=") }.flatMap { Int($0.dropFirst(name.count + 1)) } ?? -1
    }
}
