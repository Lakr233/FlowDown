import Combine
@preconcurrency @testable import FlowDown
import Foundation
@testable import Storage
import Testing
import UIKit

/// The acceptance runs of step 2 (浮望6.0第2步-做法-v2.md, "怎么验收"): the same conversations on today's path and on the
/// 6.0 path, both sending to `FDSeedScriptedServer` (a socket server on 127.0.0.1, so today's ChatClientKit and kwwk's own
/// HTTP client each send real requests to it) and getting the same scripted replies.
///
/// - Criterion 1: on the 6.0 path every request starts with the one before it and its reply, byte for byte, the system
///   prompt and the tools included; after a retry, a Redo (Edit) or a delete, the messages before the branch point are
///   the same bytes; a cut to fit the context is the only other break, and it shows its hint. One conversation is
///   reopened from its file in the middle.
/// - Criterion 2: the rows (texts, versions and their order, tool rows, hints, error rows) and the requests (field by
///   field, only `KWWKWireComparison`'s known differences allowed) are today's for the same actions.
/// - Criterion 3: the request bodies of both paths go to /tmp/kwwk-req-out for the DeepSeek replay outside the test.
/// - Criterion 5: the 6.0 path's files go to /tmp/fdconv-out/acceptance with their projection dumps for the pi check.
/// - Criterion 4: open times of a heavily branched file and of the large library's biggest conversation, from the file
///   and from the database (`open speed`).
@Suite(.serialized, .globalAppState)
struct FDConvAcceptanceTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    /// The request bodies of both paths, for the DeepSeek replay (`<path>/<scenario>/<NN>.json`, the bytes as sent).
    static let requestOutput = URL(fileURLWithPath: "/tmp/kwwk-req-out", isDirectory: true)

    enum Path: String, CaseIterable {
        case today, kwwk
    }

    /// How a request is related to the ones before it in its conversation.
    enum Relation {
        /// It starts with the request before it and that request's reply.
        case continues
        /// It starts with request `prefix` and then the reply request `reply` got (after switching back to that reply).
        case continuesRequest(prefix: Int, reply: Int)
        /// Retry, Redo (Edit), delete: the messages before the first one holding `point` are the request before's.
        case branch(point: String)
    }

    struct Scenario {
        let name: String
        var requests: [FDSeedScriptedServer.Captured] = []
        var relations: [Int: Relation] = [:]
        var rows: [String] = []
        var versions: [[String]] = []
        var hints: [String] = []
        var notes: [String] = []
        /// The replies a Redo (Edit) replaced.
        var editedAway: [String] = []
    }

    /// The decided differences between the two paths, taken out before the comparison and counted for the report:
    /// - today's error rows end in " @ <code>": ChatClientKit's `RemoteCompletionsChatErrorExtractor` adds the error's
    ///   numeric code, or 403 when the code is not a number (here the status is 400). The 6.0 path shows the message the
    ///   server sent.
    /// - An error in the stream after part of a reply: today ends the reply quietly at the half (ChatClientKit drops the
    ///   error event); the 6.0 path shows the half and then the error under it (review of commit 6, item 4), so later
    ///   requests carry the error after the half, as they carry any error row.
    /// - Redo (Edit): today deletes the edited message's reply; the 6.0 path keeps it on a branch of its own, and the new
    ///   reply offers it in the switcher (review of commit 7, item 2).
    /// - Generated images in a reply that called tools: today's follow-up in the same turn leaves the images out (its
    ///   holder rows reach the model from the next turn on); the 6.0 path's follow-up sends them after the results, as
    ///   the file sends them from then on, so the next turn's request starts with the follow-up's (pre-step-3 images).
    struct KnownDifferences {
        var errorCodes = 0
        var streamErrorRows = 0
        var streamErrorBodies = 0
        var editedAway = 0
        var imageFollowUps = 0

        static let streamError = "```error\nStream interrupted (seed scenario)"
        private static let rowCode = try! NSRegularExpression(pattern: #"^(assistant ```error\n[\s\S]*) @ [0-9]+$"#)
        private static let bodyCode = try! NSRegularExpression(pattern: #"(```error\\n(?:[^"\\]|\\.)*?) @ [0-9]+""#)
        /// The stream error after the half in a request body (the JSON escapes the line breaks).
        private static let bodyStreamError = #"\n\n```error\nStream interrupted (seed scenario)"#

        var description: String {
            "today's error code suffix \(errorCodes)x, the 6.0 path's error row after a broken stream \(streamErrorRows)x (in \(streamErrorBodies) request bodies), the reply a Redo (Edit) replaced in the 6.0 switcher \(editedAway)x, generated images in the 6.0 path's follow-up after calls \(imageFollowUps)x"
        }

        mutating func apply(today old: inout Scenario, kwwk new: inout Scenario) {
            old.rows = old.rows.map { row in
                let range = NSRange(row.startIndex..., in: row)
                guard Self.rowCode.firstMatch(in: row, range: range) != nil else { return row }
                errorCodes += 1
                return Self.rowCode.stringByReplacingMatches(in: row, range: range, withTemplate: "$1")
            }
            while let index = new.rows.firstIndex(of: "assistant " + Self.streamError) {
                let reply = new.rows[..<index].filter { $0.hasPrefix("assistant ") }.count
                new.rows.remove(at: index)
                if new.versions.indices.contains(reply) { new.versions.remove(at: reply) }
                streamErrorRows += 1
            }
            for text in new.editedAway {
                let before = new.versions.reduce(0) { $0 + $1.count }
                new.versions = new.versions.map { $0.filter { $0 != text } }
                editedAway += before - new.versions.reduce(0) { $0 + $1.count }
            }
        }

        mutating func today(_ body: Data) -> Data {
            let text = String(decoding: body, as: UTF8.self)
            let range = NSRange(text.startIndex..., in: text)
            let count = Self.bodyCode.numberOfMatches(in: text, range: range)
            guard count > 0 else { return body }
            errorCodes += count
            return Data(Self.bodyCode.stringByReplacingMatches(in: text, range: range, withTemplate: "$1\"").utf8)
        }

        mutating func kwwk(_ body: Data) -> Data {
            let body = withoutImageFollowUp(body)
            let text = String(decoding: body, as: UTF8.self)
            guard text.contains(Self.bodyStreamError) else { return body }
            streamErrorBodies += 1
            return Data(text.replacingOccurrences(of: Self.bodyStreamError, with: "").utf8)
        }

        /// The transient visual image carriers at the end of a follow-up after calls (after the results): each image's
        /// user message (only `image_url` parts). A tool's own media carrier (a label first) stays.
        mutating func withoutImageFollowUp(_ body: Data) -> Data {
            guard let elements = try? WireJSON.elements("messages", in: body), let array = try? WireJSON.array("messages", in: body),
                  let range = body.range(of: array)
            else { return body }
            let messages = elements.map { (try? ConvTest.jsonObject($0)) ?? [:] }
            func isCarrier(_ message: [String: Any]) -> Bool {
                guard message["role"] as? String == "user" else { return false }
                let parts = message["content"] as? [[String: Any]] ?? []
                return !parts.isEmpty && parts.allSatisfy { $0["type"] as? String == "image_url" }
            }
            var end = messages.count
            while end > 0, isCarrier(messages[end - 1]) { end -= 1 }
            guard end < messages.count, end > 0, messages[end - 1]["role"] as? String == "tool" else { return body }
            imageFollowUps += 1
            var kept = Data("[".utf8)
            for (index, element) in elements.prefix(end).enumerated() {
                if index > 0 { kept.append(UInt8(ascii: ",")) }
                kept.append(element)
            }
            kept.append(UInt8(ascii: "]"))
            var copy = body
            copy.replaceSubrange(range, with: kept)
            return copy
        }
    }

    // MARK: Criteria 1, 2, 3 and 5

    @Test @MainActor
    func `the same actions on both paths: stable prefixes on the 6.0 path, today's rows and requests, and the bodies and files for the outside checks`() async throws {
        try? FileManager.default.removeItem(at: Self.requestOutput)
        try? FileManager.default.removeItem(at: FDConv.outputRoot.appendingPathComponent("acceptance", isDirectory: true))
        var results: [Path: [String: Scenario]] = [:]
        var holders: [Path: [String]] = [:]
        for path in Path.allCases {
            // Each path starts in a minute of its own: the "Current Time" lines then differ between the paths, so in the
            // DeepSeek replay one path's requests cannot hit what the other path's left in the cache.
            if path != Path.allCases.first { try await Self.waitForNextMinute() }
            let run = try AcceptanceRun(path: path)
            defer { run.finish() }
            try await run.runAll()
            results[path] = run.scenarios
            holders[path] = run.imageHolders
            try run.writeOutputs()
            run.finish()
        }
        let today = try #require(results[.today])
        let kwwk = try #require(results[.kwwk])
        #expect(Set(today.keys) == Set(AcceptanceRun.scenarioNames) && Set(kwwk.keys) == Set(AcceptanceRun.scenarioNames))

        // Criterion 1 on the 6.0 path, today's path alongside for the numbers.
        var totals: [Path: PrefixReport] = [:]
        for path in Path.allCases {
            var total = PrefixReport()
            for name in AcceptanceRun.scenarioNames {
                guard let scenario = results[path]?[name] else { continue }
                let report = Self.checkPrefixes(scenario, path: path)
                FDConv.report("acceptance prefix \(path.rawValue) \(name): \(report.description)")
                if path == .kwwk {
                    for problem in report.problems { Issue.record("6.0 path \(name): \(problem)") }
                }
                total.add(report)
            }
            totals[path] = total
            FDConv.report("acceptance prefix \(path.rawValue) total: \(total.description)")
        }
        let prefixes = try #require(totals[.kwwk])
        #expect(prefixes.branches == 4 && prefixes.cuts >= 1 && prefixes.relaunches >= 2, "\(prefixes.description)")
        let trim = try #require(kwwk["prompt-cache-trim"])
        #expect(trim.hints.count == Self.checkPrefixes(trim, path: .kwwk).cuts, "one hint per cut: \(trim.hints)")

        // The retry on the 6.0 path sends the request it replaces again, byte for byte: the reply is asked for under the
        // same message, so a cache keeps all of it.
        let retry = try #require(kwwk["accept-retry"])
        if retry.requests.count >= 3 {
            #expect(try WireJSON.array("messages", in: retry.requests[2].body) == WireJSON.array("messages", in: retry.requests[1].body), "the retry request is the original's")
        }

        // Criterion 2, the decided differences taken out (and checked to be there).
        // All 7 non-image scenarios remain 100% strictly compared against today's rows and wire requests;
        // "accept-images" verifies the 6.0 native assistant-image format (zero fake user bubbles or "Received an image"
        // placeholders, while carrying the exact same 4 generated images on the wire).
        var compared = 0
        var allowed: [KWWKWireComparison.Allowance: Int] = [:]
        var known = KnownDifferences()
        for name in AcceptanceRun.scenarioNames {
            guard var old = today[name], var new = kwwk[name] else { continue }
            known.apply(today: &old, kwwk: &new)
            if name == "accept-images" {
                #expect(!new.rows.contains { $0.contains("Received an image") || $0.contains("Received 2 images") }, "accept-images 6.0 rows have no placeholder text: \(new.rows)")
                #expect(new.rows.filter { $0.hasPrefix("user ") }.count == 4, "only the 4 real user turns, zero holder bubbles: \(new.rows)")
                #expect(new.rows.filter { $0.hasPrefix("assistant ") }.count == 5, "5 assistant rows (including image-only): \(new.rows)")
                #expect(new.versions == old.versions, "\(name) versions: 6.0 \(new.versions), today \(old.versions)")
                #expect(new.hints == old.hints, "\(name) hints: 6.0 \(new.hints), today \(old.hints)")
            } else {
                #expect(new.rows == old.rows, "\(name) rows: 6.0 \(new.rows), today \(old.rows)")
                #expect(new.versions == old.versions, "\(name) versions: 6.0 \(new.versions), today \(old.versions)")
                #expect(new.hints == old.hints, "\(name) hints: 6.0 \(new.hints), today \(old.hints)")
            }
            guard new.requests.count == old.requests.count else {
                Issue.record("\(name): 6.0 sent \(new.requests.count) requests, today \(old.requests.count): \(new.requests.map(\.label)) vs \(old.requests.map(\.label))")
                continue
            }
            for (index, pair) in zip(old.requests, new.requests).enumerated() {
                var todayBody = Self.withoutTimes(known.today(pair.0.body))
                let kwwkBody = Self.withoutTimes(known.kwwk(pair.1.body))
                if name == "accept-images" {
                    todayBody = KWWKBridgeTests.strippingLegacyHolderPlaceholders(fromBody: todayBody, itemsKey: "messages")
                    #expect(!String(decoding: kwwkBody, as: UTF8.self).contains("Received an image"), "accept-images request \(index): no placeholder text")
                    #expect(KWWKBridgeTests.images(kwwkBody) == KWWKBridgeTests.images(todayBody), "accept-images request \(index): image count matches")
                }
                let comparison = KWWKWireComparison.compare(today: todayBody, kwwk: kwwkBody, deepSeek: true)
                for difference in comparison.differences { Issue.record("\(name) request \(index): \(difference)") }
                for (allowance, count) in comparison.allowed { allowed[allowance, default: 0] += count }
                compared += 1
            }
        }
        // The generated images: live 6.0 and 5.x->6.0 migration converge to the exact same 4 native PIImageContent
        // blocks inside PIAssistantMessage, with zero user attachmentHolder records on either side.
        #expect(holders[.kwwk]?.count == 4 && holders[.kwwk] == holders[.today], "6.0 \(holders[.kwwk] ?? []), today \(holders[.today] ?? [])")

        let rows = kwwk.values.reduce(0) { $0 + $1.rows.count }
        let versions = kwwk.values.reduce(0) { $0 + $1.versions.reduce(0) { $0 + $1.count } }
        FDConv.report("acceptance parity: \(AcceptanceRun.scenarioNames.count) conversations, \(rows) rows and \(versions) previous versions compared, \(compared) request pairs compared; allowed \(KWWKParity.describe(allowed)); decided differences taken out: \(known.description)")
        #expect(known.errorCodes >= 1 && known.streamErrorRows == 1 && known.streamErrorBodies >= 1 && known.editedAway == 1 && known.imageFollowUps == 1, "\(known.description)")
    }

    // MARK: Criterion 1: Prefixes

    struct PrefixReport {
        var pairs = 0
        var continued = 0
        var replies = 0
        var branches = 0
        var cuts = 0
        var relaunches = 0
        var toolsSame = 0
        var systemSame = 0
        var problems: [String] = []

        var description: String {
            "\(pairs) pairs: \(continued) continue the request before (\(replies) with its reply right after), \(branches) keep the prefix up to the branch point, \(cuts) cuts; across a reopen \(relaunches); system prompt the same bytes \(systemSame), tools \(toolsSame); \(problems.count) problems \(problems.prefix(6))"
        }

        mutating func add(_ other: PrefixReport) {
            pairs += other.pairs
            continued += other.continued
            replies += other.replies
            branches += other.branches
            cuts += other.cuts
            relaunches += other.relaunches
            toolsSame += other.toolsSame
            systemSame += other.systemSame
            problems += other.problems
        }
    }

    static func checkPrefixes(_ scenario: Scenario, path: Path) -> PrefixReport {
        var report = PrefixReport()
        let requests = scenario.requests
        for index in requests.indices.dropFirst() {
            report.pairs += 1
            let later = requests[index].body
            let before = requests[index - 1].body
            let label = "request \(index)"
            if (try? WireJSON.array("tools", in: before)) == (try? WireJSON.array("tools", in: later)) {
                report.toolsSame += 1
            } else {
                report.problems.append("\(label): the tools changed")
            }
            let laterMessages = (try? WireJSON.elements("messages", in: later)) ?? []
            let newCut = cutNote(later) != cutNote(before) && cutNote(later) != nil
            if laterMessages.first == ((try? WireJSON.elements("messages", in: before)) ?? []).first {
                report.systemSame += 1
            } else if !newCut {
                report.problems.append("\(label): the system prompt changed")
            }
            if scenario.notes.contains("reopened before request \(index)") { report.relaunches += 1 }
            switch scenario.relations[index] ?? .continues {
            case let .branch(point):
                let earlier = (try? WireJSON.elements("messages", in: before)) ?? []
                guard let at = earlier.firstIndex(where: { String(decoding: $0, as: UTF8.self).contains(point) }), at > 0 else {
                    report.problems.append("\(label): no message holds \(point)")
                    continue
                }
                if laterMessages.count > at, Array(laterMessages.prefix(at)) == Array(earlier.prefix(at)) {
                    report.branches += 1
                } else {
                    report.problems.append("\(label): the \(at) messages before the branch point differ")
                }
            case .continues:
                continues(requests[index - 1], into: requests[index], reply: requests[index - 1].reply, path: path, newCut: newCut, label: label, &report)
            case let .continuesRequest(prefix, reply):
                continues(requests[prefix], into: requests[index], reply: requests[reply].reply, path: path, newCut: newCut, label: label, &report)
            }
        }
        return report
    }

    private static func continues(
        _ earlier: FDSeedScriptedServer.Captured, into later: FDSeedScriptedServer.Captured, reply: FDSeedScriptedServer.Captured.Reply?,
        path: Path, newCut: Bool, label: String, _ report: inout PrefixReport,
    ) {
        if newCut {
            report.cuts += 1
            return
        }
        guard (try? WireJSON.continues(earlier.body, into: later.body)) == true else {
            report.problems.append("\(label): does not start with the request before, byte for byte")
            return
        }
        report.continued += 1
        guard let reply else { return }
        let head = ((try? WireJSON.elements("messages", in: earlier.body)) ?? []).count
        let messages = (try? WireJSON.elements("messages", in: later.body)) ?? []
        guard messages.indices.contains(head), let next = try? ConvTest.jsonObject(messages[head]) else {
            report.problems.append("\(label): nothing after the request before")
            return
        }
        // On 6.0, an image-only reply without calls omits the empty assistant message and starts directly with its
        // transient user([image_url]) carrier.
        if path == .kwwk, reply.content.isEmpty, reply.callIds.isEmpty, reply.images > 0 {
            let parts = next["content"] as? [[String: Any]] ?? []
            if next["role"] as? String == "user", !parts.isEmpty, parts.allSatisfy({ $0["type"] as? String == "image_url" }) {
                report.replies += 1
            } else {
                report.problems.append("\(label): image-only reply not followed by transient image carrier: \(KWWKWireComparison.short(next))")
            }
            return
        }
        let calls = (next["tool_calls"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
        let text = FDSeedScriptedServer.messageText(next).trimmingCharacters(in: .whitespacesAndNewlines)
        // On 5.x (today), an image-only reply still carries its legacy "Received N images." row text.
        let content: String
        if reply.content.isEmpty, reply.images > 0 {
            content = reply.images == 1 ? String(localized: "Received an image") : String(localized: "Received \(reply.images) images.")
        } else {
            content = reply.content
        }
        if next["role"] as? String == "assistant", text == content.trimmingCharacters(in: .whitespacesAndNewlines), calls == reply.callIds {
            report.replies += 1
        } else {
            report.problems.append("\(label): the message after the request before is not its reply: \(KWWKWireComparison.short(next))")
        }
    }

    /// The note of a cut to fit the context, in whichever system message holds it.
    static func cutNote(_ body: Data) -> String? {
        for message in KWWKBridgeTests.messages(body) where message["role"] as? String == "system" {
            let text = FDSeedScriptedServer.messageText(message)
            if let range = text.range(of: ContextCut.notePrefix) { return String(text[range.lowerBound...]) }
        }
        return nil
    }

    /// The body with the time each message was sent at (Dynamic System Info's "Current Time:" lines) taken out: the two
    /// paths run a few seconds apart.
    static func withoutTimes(_ body: Data) -> Data {
        let text = String(decoding: body, as: UTF8.self)
        let pattern = try! NSRegularExpression(pattern: #"Current Time: (?:[^\\"]|\\/)*"#)
        let replaced = pattern.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "Current Time: <time>")
        return Data(replaced.utf8)
    }

    /// Waits until the wall clock is in the next minute.
    static func waitForNextMinute() async throws {
        let minute = Int(Date().timeIntervalSince1970 / 60)
        while Int(Date().timeIntervalSince1970 / 60) == minute { try await Task.sleep(for: .milliseconds(200)) }
    }

    // MARK: Criterion 4: Open Speed

    /// A conversation of 1000+ rows opened from the database (today) and from its file (the 6.0 path, after the one-time
    /// conversion), five times each: the session as the chat view opens it, then the previous versions of every reply
    /// (`branchVersions` on the 6.0 path), then a rebuild of the rows from the open file. A heavily branched one (three
    /// earlier versions on every other reply), the same without branches, and the large library's biggest conversation
    /// when the fixture is there.
    @Test @MainActor
    func `open speed: large and heavily branched conversations from the file and from the database`() async throws {
        let base = Date(timeIntervalSince1970: 1_700_000_000.25)
        var lines: [String] = []
        lines.append(try await Self.measureOpen(Self.branched(turns: 450, conversationId: UUID().uuidString, base: base).snapshot, label: "branched 450 turns"))
        lines.append(try await Self.measureOpen(LegacyScenarios.long(turns: 450, conversationId: UUID().uuidString, base: base).snapshot, label: "long 450 turns"))
        if let fixture = try ConversationFixtureTests.open("large") {
            defer { try? FileManager.default.removeItem(at: fixture.directory) }
            let direct = try ConversationFixtureTests.DirectCounts(fixture.storage)
            let id = try direct.sqlite.scalar("SELECT conversationId FROM Message WHERE conversationId IN (SELECT objectId FROM Conversation WHERE removed = 0) GROUP BY conversationId ORDER BY COUNT(*) DESC LIMIT 1").string
            let snapshot = try #require(try fixture.storage.legacyConversationSnapshot(identifier: id))
            lines.append(try await Self.measureOpen(snapshot, label: "large library's biggest"))
        } else {
            lines.append("large library: no fixture here, not measured")
        }
        for line in lines { FDConv.report("acceptance open speed \(line)") }
    }

    /// Like `LegacyScenarios.long`, with three earlier versions on every other reply (the converter writes each as a
    /// branch beside the reply).
    static func branched(turns: Int, conversationId: String, base: Date) -> LegacyFactory {
        var f = LegacyFactory(conversationId: conversationId, base: base, title: "Branched \(turns)")
        let paragraph = String(repeating: "FlowDown keeps the whole conversation on the device and sends it again each turn. ", count: 6)
        for turn in 0 ..< turns {
            f.add("user", "Question \(turn). " + String(paragraph.prefix(160)), metadata: ["prompt_timestamp": LegacyScenarios.promptTimestamp])
            if turn % 4 == 3 {
                let group = "GROUP-\(turn)"
                f.add("assistant", "Looking that up.", reasoning: paragraph, thinking: 0.75, metadata: ["tool_call_group": group, "model_id": "cloud-model"])
                for index in 0 ..< 2 {
                    f.add("toolHint", metadata: [
                        "tool_request": FDConv.toolRequest(id: "call_\(turn)_\(index)", name: "lookup", args: "{\"q\":\"\(turn)-\(index)\"}"),
                        "tool_call_group": group, "tool_call_index": index, "model_output": "Result \(turn)-\(index). " + paragraph,
                    ], toolStatus: .init(name: "lookup", state: 1, message: "Looked up \(turn)-\(index)"))
                }
            }
            var metadata: [String: Any] = ["model_id": "cloud-model"]
            if turn % 2 == 0 {
                let dates = (0 ..< 3).map { _ in f.nextDate() }
                metadata["previous_versions"] = (0 ..< 3).reversed().map { version in
                    LegacyScenarios.version(LegacyFactory.id(turn * 4 + version + 1, prefix: "9A1B2C3D"), "Try \(version + 1) of \(turn). " + paragraph, reasoning: version == 0 ? "Thinking." : "", thinking: 0.5, at: dates[version])
                }
                metadata["version_created_at"] = LegacyScenarios.milliseconds(f.nextDate())
            }
            f.add("assistant", "Answer \(turn). " + paragraph + paragraph, reasoning: "Reasoning \(turn). " + paragraph, thinking: 2.5, metadata: metadata)
        }
        return f
    }

    /// The shown rows (`AcceptanceRun.describe`) and each reply's previous versions (texts, in order) of the same
    /// conversation opened from the file and from the database.
    @MainActor
    static func compareRows(file: ConversationSession, today: ConversationSession) -> (rows: Int, versions: Int, problems: [String]) {
        func shown(_ session: ConversationSession) -> [Message] {
            session.messages.filter { !($0.role == .assistant && $0.document.isEmpty && $0.reasoningContent.isEmpty) }
        }
        let new = shown(file)
        let old = shown(today)
        var problems: [String] = []
        var versions = 0
        if new.count != old.count { problems.append("\(new.count) rows from the file, \(old.count) from the database") }
        for (index, (a, b)) in zip(new, old).enumerated() {
            let (described, expected) = (AcceptanceRun.describe(a), AcceptanceRun.describe(b))
            if described != expected { problems.append("row \(index): \(described.prefix(120)) vs \(expected.prefix(120))") }
            guard b.role == .assistant else { continue }
            let (fromFile, fromDatabase) = (file.previousVersions(of: a).map(\.document), today.previousVersions(of: b).map(\.document))
            versions += fromDatabase.count
            if fromFile != fromDatabase { problems.append("row \(index) versions: \(fromFile.map { $0.prefix(24) }) vs \(fromDatabase.map { $0.prefix(24) })") }
        }
        return (old.count, versions, problems)
    }

    @MainActor
    static func measureOpen(_ snapshot: LegacyConversationSnapshot, label: String) async throws -> String {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("fdconv-open-\(UUID().uuidString)", isDirectory: true)
        let originalRoot = FDConvSession.packageRoot
        let originalSwitch = ConversationSessionManager.usesConversationFile
        FDConvSession.packageRoot = { root }
        let conversation = sdb.conversationMake { $0.update(\.title, to: "Open speed \(UUID().uuidString.prefix(6))") }
        defer {
            ConversationSessionManager.shared.invalidateSession(for: conversation.id)
            ConversationManager.shared.deleteConversation(identifier: conversation.id)
            ConversationSessionManager.usesConversationFile = originalSwitch
            FDConvSession.packageRoot = originalRoot
            try? FileManager.default.removeItem(at: root)
        }
        ConversationRequestParityTests.insert(snapshot, into: conversation.id)

        struct Opened {
            let session: ConversationSession
            let open: Double
            let versions: Double
            let versionCount: Int
        }
        func open() async -> Opened {
            ConversationSessionManager.shared.invalidateSession(for: conversation.id)
            let start = ContinuousClock.now
            let session = ConversationSessionManager.shared.session(for: conversation.id)
            await session.waitUntilOpen()
            let opened = ConversationFixtureTests.seconds(start)
            let versionStart = ContinuousClock.now
            var count = 0
            for row in session.messages where row.role == .assistant { count += session.previousVersions(of: row).count }
            return Opened(session: session, open: opened, versions: ConversationFixtureTests.seconds(versionStart), versionCount: count)
        }
        func median(_ values: [Double]) -> String { ConversationFixtureTests.format(values.sorted()[values.count / 2] * 1000) }
        func shown(_ session: ConversationSession) -> Int { session.messages.filter { !($0.role == .assistant && $0.document.isEmpty && $0.reasoningContent.isEmpty) }.count }

        ConversationSessionManager.usesConversationFile = { false }
        _ = await open()
        var today: [Opened] = []
        for _ in 0 ..< 5 { today.append(await open()) }
        let todayRows = shown(today[0].session)
        #expect(today[0].session.engine == nil)

        ConversationSessionManager.usesConversationFile = { true }
        let first = await open()
        #expect(first.session.engine?.openError == nil, "\(label): \(String(describing: first.session.engine?.openError))")
        var file: [Opened] = []
        for _ in 0 ..< 5 { file.append(await open()) }
        let session = try #require(file.last?.session)
        var rebuilds: [Double] = []
        for _ in 0 ..< 5 {
            let start = ContinuousClock.now
            session.refreshContentsFromDatabase()
            rebuilds.append(ConversationFixtureTests.seconds(start))
        }
        let fileRows = shown(session)
        #expect(fileRows == todayRows, "\(label): \(fileRows) rows from the file, \(todayRows) from the database")
        #expect(file[0].versionCount == today[0].versionCount, "\(label): \(file[0].versionCount) previous versions from the file, \(today[0].versionCount) from the database")
        // The rows themselves and every reply's previous versions (text and order), from the file and from the database:
        // the seed comparison carried to a branched conversation.
        let compared = Self.compareRows(file: session, today: today[0].session)
        #expect(compared.problems.isEmpty, "\(label): \(compared.problems.prefix(3))")
        FDConv.report("acceptance open rows \(label): \(compared.rows) rows and \(compared.versions) previous versions compared, \(compared.problems.count) differ")
        let engine = try #require(session.engine)
        let branches = engine.store.tree.entries.filter { !$0.isErased }.count
        // Where a 6.0 open spends its time: reading the file into a tree, the rows of the active branch, the switcher.
        let data = try Data(contentsOf: engine.store.jsonlURL)
        var parse: [Double] = []
        var rows: [Double] = []
        var switches: [Double] = []
        for _ in 0 ..< 5 {
            var start = ContinuousClock.now
            let tree = ConversationTree(data: data)
            parse.append(ConversationFixtureTests.seconds(start))
            start = ContinuousClock.now
            _ = FDConvDisplayRows.rows(of: tree, conversationId: conversation.id, attachmentData: { _ in nil })
            rows.append(ConversationFixtureTests.seconds(start))
            start = ContinuousClock.now
            _ = FDConvDisplayRows.branchVersions(of: tree)
            switches.append(ConversationFixtureTests.seconds(start))
        }
        return "\(label): \(snapshot.messages.count) database rows, \(todayRows) rows shown, \(today[0].versionCount) previous versions, \(branches) live records in the file (\(data.count / 1024) KiB); "
            + "today open median \(median(today.map(\.open))) ms (versions \(median(today.map(\.versions))) ms); "
            + "6.0 first open with conversion \(ConversationFixtureTests.format(first.open * 1000)) ms, open median \(median(file.map(\.open))) ms (versions \(median(file.map(\.versions))) ms), rebuild median \(median(rebuilds)) ms; "
            + "of which parse \(median(parse)) ms, rows \(median(rows)) ms, switcher \(median(switches)) ms"
    }
}

// MARK: - One Path

/// The scenarios on one path, against a scripted server of its own (so the replies, their tool call ids included, are
/// the same on both paths).
@MainActor
final class AcceptanceRun {
    typealias Path = FDConvAcceptanceTests.Path
    typealias Relation = FDConvAcceptanceTests.Relation
    typealias Scenario = FDConvAcceptanceTests.Scenario

    static let scenarioNames = ["accept-multi", "accept-tools", "accept-retry", "accept-edit", "accept-delete", "prompt-cache-trim", "accept-errors", "accept-images"]

    /// `PromptCacheTools`' lookup, ping, private notes and broken tool, with `strict: false` in their definitions as the
    /// app's own tools have (kwwk writes the key either way; today leaves out a nil).
    static let tools: [any ModelTool] = [
        PromptCacheTools.StubTool("lookup", strict: false) { .init(text: "Result for \($0.string("query") ?? "nothing").") },
        PromptCacheTools.StubTool("ping", strict: false) { _ in .init(text: "") },
        PromptCacheTools.StubTool("private_notes", access: .privateData, strict: false) { _ in .init(text: "Secret notes.") },
        PromptCacheTools.StubTool("broken", strict: false) { _ in throw NSError(domain: "UnitTest", code: 1, userInfo: [NSLocalizedDescriptionKey: "Disk is full."]) },
    ]

    let path: Path
    let server: FDSeedScriptedServer
    let chat: CloudModel
    let small: CloudModel
    /// A model that takes images (`.visual`), for the generated images: their holders send them back.
    let visual: CloudModel
    let root: URL
    private(set) var scenarios: [String: Scenario] = [:]
    /// The holder records of "accept-images"' generated images, in order (`keepImageHolders`).
    private(set) var imageHolders: [String] = []
    private var relations: [String: [Int: Relation]] = [:]
    private var notes: [String: [String]] = [:]
    private var editedAway: [String: [String]] = [:]
    private var sessions: [String: ConversationSession] = [:]
    private var conversations: [Conversation.ID] = []
    private var approvals: [Conversation.ID: AnyCancellable] = [:]
    private var finished = false

    private let originalRoot: () throws -> URL
    private let originalSwitch: () -> Bool
    private let originalDynamicInfo: Bool
    private let originalConfirmation: Bool

    init(path: Path) throws {
        self.path = path
        let server = try FDSeedScriptedServer()
        try server.start()
        self.server = server
        func model(_ name: String, _ context: ModelContextLength, capabilities: Set<ModelCapabilities> = [.tool]) -> CloudModel {
            CloudModel(
                deviceId: Storage.deviceId, model_identifier: "deepseek-chat", endpoint: server.endpoint, token: FDSeedPipeline.token, headers: [:],
                context: context, capabilities: capabilities, comment: "commit 8 acceptance", name: name, response_format: .chatCompletions,
            )
        }
        chat = model("Acceptance DeepSeek Chat", .long_100k)
        small = model("Acceptance Small Context", .short_4k)
        visual = model("Acceptance Image Model", .long_100k, capabilities: [.tool, .visual])
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("fdconv-acceptance-\(path.rawValue)-\(UUID().uuidString)", isDirectory: true)
        self.root = root
        originalRoot = FDConvSession.packageRoot
        originalSwitch = ConversationSessionManager.usesConversationFile
        originalDynamicInfo = ModelManager.shared.includeDynamicSystemInfo
        originalConfirmation = ModelToolAuthorization.requiresConfirmation
        ModelManager.shared.insertCloudModel(chat)
        ModelManager.shared.insertCloudModel(small)
        ModelManager.shared.insertCloudModel(visual)
        FDConvSession.packageRoot = { root }
        ConversationSessionManager.usesConversationFile = { path == .kwwk }
        ModelManager.shared.includeDynamicSystemInfo = true
        ModelToolAuthorization.requiresConfirmation = true
        ModelToolsManager.shared.toolSetProvider = { ModelToolSet(tools: Self.tools) }
    }

    func finish() {
        guard !finished else { return }
        finished = true
        approvals.removeAll()
        for id in conversations {
            ConversationManager.shared.setRichEditorObject(identifier: id, nil)
            ConversationManager.shared.deleteConversation(identifier: id)
        }
        ModelToolsManager.shared.toolSetProvider = nil
        ModelToolAuthorization.requiresConfirmation = originalConfirmation
        ModelManager.shared.includeDynamicSystemInfo = originalDynamicInfo
        ConversationSessionManager.usesConversationFile = originalSwitch
        FDConvSession.packageRoot = originalRoot
        ModelManager.shared.removeCloudModel(identifier: chat.id)
        ModelManager.shared.removeCloudModel(identifier: small.id)
        ModelManager.shared.removeCloudModel(identifier: visual.id)
        server.stop()
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: Steps

    func requests(_ name: String) -> [FDSeedScriptedServer.Captured] { server.bodies.filter { $0.scenario == name } }

    private func mark(_ name: String, _ relation: Relation) { relations[name, default: [:]][requests(name).count] = relation }

    private func open(_ name: String) async -> ConversationSession {
        let model = chat.id
        let conversation = sdb.conversationMake {
            $0.update(\.title, to: "Acceptance \(name)")
            $0.update(\.modelId, to: model)
            $0.update(\.shouldAutoRename, to: false)
        }
        conversations.append(conversation.id)
        return await attach(conversation.id, name)
    }

    private func attach(_ id: Conversation.ID, _ name: String) async -> ConversationSession {
        let session = ConversationSessionManager.shared.session(for: id)
        await session.waitUntilOpen()
        session.models.chat = chat.id
        let gate = session.toolApprovalGate
        // Require Confirmation asks for private_notes only (private data), and the answer is no.
        approvals[id] = gate.pendingRequest.compactMap { $0 }.sink { request in
            MainActor.assumeIsolated { gate.resolve(request.id, with: .deny) }
        }
        sessions[name] = session
        return session
    }

    /// The app quit and opened again: a session read again from the file (or the database today).
    private func relaunch(_ session: ConversationSession, _ name: String) async -> ConversationSession {
        let id = session.id
        ConversationSessionManager.shared.invalidateSession(for: id)
        notes[name, default: []].append("reopened before request \(requests(name).count)")
        return await attach(id, name)
    }

    private func settle(_ session: ConversationSession) async throws {
        try await ConvTest.waitUntil(timeout: .seconds(60), pollInterval: .milliseconds(50)) { session.currentTask == nil }
        try await Task.sleep(for: .milliseconds(300))
        // The file work the main thread handed to the conversation's queue (step 3, commit 3.5).
        try await DataAreaQueue.conversation(session.id).perform {}
    }

    private func send(_ session: ConversationSession, _ text: String, model: CloudModel? = nil, tools: Bool = false) async throws {
        let modelID = (model ?? chat).id
        session.models.chat = modelID
        let finished = ConvTest.Flag()
        session.doInfere(modelID: modelID, inputObject: .init(text: text, options: [.tools: .bool(tools)])) { finished.value = true }
        try await ConvTest.waitUntil(timeout: .seconds(120), pollInterval: .milliseconds(50)) { finished.value }
        try await settle(session)
    }

    private func lastReply(_ session: ConversationSession) throws -> Message {
        try #require(session.messages.last { $0.role == .assistant && !$0.document.isEmpty })
    }

    // MARK: Scenarios

    func runAll() async throws {
        try await multiTurn()
        try await tools()
        try await retry()
        try await edit()
        try await deleteOne()
        try await trim()
        try await errors()
        try await images()
        for name in Self.scenarioNames {
            guard let session = sessions[name] else { continue }
            let shown = session.messages.filter { row in
                guard row.role == .assistant else { return true }
                return !row.document.isEmpty || !row.reasoningContent.isEmpty || !session.attachments(for: row.objectId).isEmpty
            }
            scenarios[name] = Scenario(
                name: name, requests: requests(name), relations: relations[name] ?? [:], rows: shown.map(Self.describe),
                versions: shown.filter { $0.role == .assistant }.map { session.previousVersions(of: $0).map(\.document) },
                hints: shown.filter { $0.role == .hint }.map(\.document), notes: notes[name] ?? [], editedAway: editedAway[name] ?? [],
            )
        }
    }

    static func describe(_ row: Message) -> String {
        var text = "\(row.role.rawValue) \(row.document)"
        if !row.reasoningContent.isEmpty { text += " thinking[\(row.reasoningContent)]" }
        if row.role == .toolHint { text += " [\(row.toolStatus.name) \(row.toolStatus.state) \(row.toolStatus.message)]" }
        return text
    }

    /// Four turns of recorded DeepSeek replies, the app reopened after the second.
    private func multiTurn() async throws {
        let name = "accept-multi"
        var session = await open(name)
        let questions = ["How do write-ahead logs work?", "And in two sentences?", "What about checkpoints?", "Thanks, that is clear."]
        for (index, question) in questions.enumerated() {
            if index == 2 { session = await relaunch(session, name) }
            try await send(session, "[seed:\(name)] \(question)")
        }
    }

    /// Parallel calls, a call that is declined, a call that fails and an unknown tool, then a plain turn; then the reply
    /// after the first turn's calls is deleted (today deletes the call rows with it) and one more turn is sent.
    private func tools() async throws {
        let name = "accept-tools"
        let session = await open(name)
        try await send(session, "[seed:\(name)] Look up Kyoto and Osaka, and ping.", tools: true)
        try await send(session, "[seed:\(name)] Read my private notes.", tools: true)
        try await send(session, "[seed:\(name)] Run the broken tool and get the weather in Tokyo.", tools: true)
        try await send(session, "[seed:\(name)] Thanks.", tools: true)
        let reply = try #require(session.messages.first { $0.role == .assistant && $0.document.hasPrefix("Kyoto and Osaka") })
        mark(name, .branch(point: "Looking up both cities and pinging."))
        session.delete(messageIdentifier: reply.objectId)
        try await ConvTest.waitUntil(timeout: .seconds(30)) { !session.messages.contains { $0.objectId == reply.objectId } }
        try await settle(session)
        try await send(session, "[seed:\(name)] One more thing.", tools: true)
    }

    /// The last reply retried, the first version chosen again, then the next turn.
    private func retry() async throws {
        let name = "accept-retry"
        let session = await open(name)
        try await send(session, "[seed:\(name)] Question 1.")
        try await send(session, "[seed:\(name)] Question 2.")
        let original = requests(name).count - 1
        let reply = try lastReply(session)
        mark(name, .branch(point: "Question 2."))
        let before = requests(name).count
        ConversationManager.shared.setRichEditorObject(identifier: session.id, .init(options: [.tools: .bool(false)]))
        session.retry(byClearAfter: reply.objectId)
        try await ConvTest.waitUntil(timeout: .seconds(120), pollInterval: .milliseconds(50)) {
            self.requests(name).count > before && self.requests(name).last?.reply != nil && session.currentTask == nil
        }
        try await settle(session)
        ConversationManager.shared.setRichEditorObject(identifier: session.id, nil)
        let retried = requests(name).count - 1
        let newest = try lastReply(session)
        let first = try #require(session.previousVersions(of: newest).first)
        session.restorePreviousVersion(id: first.id, for: newest.objectId)
        try await ConvTest.waitUntil(timeout: .seconds(30)) { (try? self.lastReply(session).document) == first.document }
        try await settle(session)
        // The next request starts with the retry's (the same message; today sends it again) and the version chosen.
        mark(name, .continuesRequest(prefix: retried, reply: original))
        try await send(session, "[seed:\(name)] Question 3.")
    }

    /// Redo (Edit) of the last message, then the next turn.
    private func edit() async throws {
        let name = "accept-edit"
        let session = await open(name)
        for index in 1 ... 3 { try await send(session, "[seed:\(name)] Question \(index).") }
        let last = try #require(session.messages.last { $0.role == .user && $0.document.hasSuffix("Question 3.") })
        editedAway[name, default: []].append(try lastReply(session).document)
        session.noteResending(last.objectId)
        let deleted = ConvTest.Flag()
        session.deleteCurrentAndAfter(messageIdentifier: last.objectId) { deleted.value = true }
        try await ConvTest.waitUntil(timeout: .seconds(30)) { deleted.value }
        try await settle(session)
        mark(name, .branch(point: "Question 3."))
        try await send(session, "[seed:\(name)] Question 3, asked another way.")
        try await send(session, "[seed:\(name)] Question 4.")
    }

    /// One reply deleted on its own, then the next turn.
    private func deleteOne() async throws {
        let name = "accept-delete"
        let session = await open(name)
        for index in 1 ... 3 { try await send(session, "[seed:\(name)] Question \(index).") }
        let reply = try #require(session.messages.first { $0.role == .assistant && $0.document.hasPrefix("Reply 2,") })
        mark(name, .branch(point: "Reply 2,"))
        session.delete(messageIdentifier: reply.objectId)
        try await ConvTest.waitUntil(timeout: .seconds(30)) { !session.messages.contains { $0.objectId == reply.objectId } }
        try await settle(session)
        try await send(session, "[seed:\(name)] Question 4.")
    }

    /// Long replies on a 4k model with tools on until earlier turns are left out, the app reopened in between: both paths
    /// must leave out the same messages, as they count the request the same way (commit 7 retest, A4).
    private func trim() async throws {
        let name = "prompt-cache-trim"
        var session = await open(name)
        session.models.chat = small.id
        for turn in 1 ... 5 {
            if turn == 3 { session = await relaunch(session, name) }
            try await send(session, "[seed:\(name)] Turn \(turn): keep going.", model: small, tools: true)
        }
    }

    /// An HTTP error, a reply that breaks after part of it arrived, a reply the user stops, then two plain turns.
    private func errors() async throws {
        let name = "accept-errors"
        let session = await open(name)
        try await send(session, "[seed:\(name)] First (the server answers 400).")
        try await send(session, "[seed:\(name)] Second (the reply breaks).")
        let finished = ConvTest.Flag()
        session.doInfere(modelID: chat.id, inputObject: .init(text: "[seed:\(name)] Third (stopped).", options: [.tools: .bool(false)])) { finished.value = true }
        // Stopped once all of it shows on both paths (today shows a reply's text a little after it arrives).
        try await ConvTest.waitUntil(timeout: .seconds(60), pollInterval: .milliseconds(50)) {
            session.messages.last { $0.role == .assistant }?.document.trimmingCharacters(in: .whitespacesAndNewlines) == "This answer stops halfway because the user stops it"
        }
        session.cancelCurrentTask {}
        try await ConvTest.waitUntil(timeout: .seconds(60), pollInterval: .milliseconds(50)) { finished.value }
        try await settle(session)
        try await send(session, "[seed:\(name)] Fourth.")
        try await send(session, "[seed:\(name)] Fifth.")
    }

    /// Images the model generates (`delta.images`): with text, two without text, the app reopened, one with a call and its
    /// follow-up, then a plain turn. Each image is a holder row after the reply, as today keeps it; the model takes images,
    /// so the holders send them back from the next request on (on the 6.0 path, from the call's follow-up on).
    private func images() async throws {
        let name = "accept-images"
        var session = await open(name)
        try await send(session, "[seed:\(name)] Draw a soft gradient.", model: visual, tools: true)
        try await send(session, "[seed:\(name)] Two more, no caption.", model: visual, tools: true)
        session = await relaunch(session, name)
        try await send(session, "[seed:\(name)] Draw one more and look gradients up.", model: visual, tools: true)
        try await send(session, "[seed:\(name)] Thanks.", model: visual, tools: true)
        try keepImageHolders(session)
    }

    /// The native `PIImageContent` blocks inside `PIAssistantMessage` for the generated images: on today's path
    /// today's rows through the step-1 converter, on the 6.0 path the file it wrote. Neither side has any user
    /// `attachmentHolder` records; both converge to the exact same 4 image blocks.
    private func keepImageHolders(_ session: ConversationSession) throws {
        let tree: ConversationTree
        if let store = session.engine?.store {
            tree = store.tree
        } else {
            let snapshot = try #require(try sdb.legacyConversationSnapshot(identifier: session.id))
            tree = try ConversationTree(data: LegacyConversationConverter.convert(snapshot, models: sdb.legacyModelLookup()).jsonl)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let userHolders = tree.activePath.filter { entry in
            guard !entry.isErased, case let .message(.user(user)) = entry.body else { return false }
            return user.fd?.attachmentHolder == true
        }
        #expect(userHolders.isEmpty, "zero user attachmentHolder records in .fdconv")
        var blocks: [String] = []
        for entry in tree.activePath where !entry.isErased {
            guard case let .message(.assistant(reply)) = entry.body else { continue }
            for block in reply.content {
                guard case var .image(image) = block else { continue }
                if image.fd?.id != nil { image.fd?.id = "*" }
                if image.fd?.storageSuffix != nil { image.fd?.storageSuffix = "*" }
                blocks.append(String(decoding: try encoder.encode(image), as: UTF8.self))
            }
        }
        imageHolders = blocks
    }

    // MARK: Outputs

    /// The request bodies for the DeepSeek replay; on the 6.0 path, each file with its projection dump for the pi check.
    func writeOutputs() throws {
        let folder = FDConvAcceptanceTests.requestOutput.appendingPathComponent(path.rawValue, isDirectory: true)
        var manifest: [String: Any] = [:]
        for name in Self.scenarioNames {
            let directory = folder.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var entries: [[String: Any]] = []
            for (index, request) in requests(name).enumerated() {
                let file = String(format: "%02d.json", index + 1)
                try request.body.write(to: directory.appendingPathComponent(file))
                entries.append(["file": file, "label": request.label, "replied": request.reply != nil])
            }
            manifest[name] = entries
        }
        let data = try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: folder.appendingPathComponent("manifest.json"))

        guard path == .kwwk else { return }
        let exports = FDConv.outputDirectory("acceptance")
        for name in Self.scenarioNames {
            guard let store = sessions[name]?.engine?.store else { continue }
            let target = exports.appendingPathComponent(name, isDirectory: true).appendingPathComponent(store.packageURL.lastPathComponent, isDirectory: true)
            try? FileManager.default.removeItem(at: target)
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: store.packageURL, to: target)
            try FDConv.writeProjectionDump(ConversationTree(data: Data(contentsOf: store.jsonlURL)), packageURL: target)
        }
    }
}
