import Foundation
@testable import Storage
import Testing

@Suite
struct ConversationMergeTests {
    static let sessionId = "merge-session"
    static let header = #"{"cwd":"","id":"merge-session","timestamp":"2025-12-15T00:00:00.000Z","type":"session","version":3}"#

    static func ts(_ ms: Int64) -> String { ConversationTimestamp.string(milliseconds: 1_765_756_800_000 + ms) }

    static func message(_ id: String, parent: String?, ms: Int64, text: String, rev: Int64? = nil, pts: Int64? = nil, versionOf: String? = nil, role: String = "user") -> ConversationEntry {
        let agent: PIAgentMessage = role == "assistant"
            ? .assistant(PIAssistantMessage(content: [.text(PITextContent(text: text))], api: "", provider: "", model: "", stopReason: "stop", timestamp: ms, fd: versionOf.map { MessageFD(versionOf: $0) }))
            : .user(PIUserMessage(content: .blocks([.text(PITextContent(text: text))]), timestamp: ms))
        return ConversationEntry(id: id, parentId: parent, timestamp: ts(ms), fd: EntryFD(rev: rev, pts: pts), body: .message(agent))
    }

    static func file(_ entries: [ConversationEntry], header: String = header) throws -> Data {
        var data = Data((header + "\n").utf8)
        for entry in entries { data = try ConversationFileWriter.appending(entry, to: data) }
        return data
    }

    static func ids(_ data: Data) -> [String] { ConversationFileContents.parse(data).lines.compactMap(\.id) }

    /// Every order and grouping of the inputs, and repeats, merge to the same bytes.
    static func expectAlgebra(_ files: [Data], sourceLocation: SourceLocation = #_sourceLocation) throws -> Data {
        let reference = try ConversationMerge.merge(files).data
        func permutations(_ items: [Int]) -> [[Int]] {
            guard items.count > 1 else { return [items] }
            return items.indices.flatMap { index -> [[Int]] in
                var rest = items
                let head = rest.remove(at: index)
                return permutations(rest).map { [head] + $0 }
            }
        }
        for order in permutations(Array(files.indices)) {
            let ordered = order.map { files[$0] }
            #expect(try ConversationMerge.merge(ordered).data == reference, "commutativity \(order)", sourceLocation: sourceLocation)
            // Left fold, right fold: associativity.
            var left = ordered[0]
            for next in ordered.dropFirst() { left = try ConversationMerge.merge([left, next]).data }
            #expect(left == reference, "left fold \(order)", sourceLocation: sourceLocation)
            var right = ordered[ordered.count - 1]
            for next in ordered.dropLast().reversed() { right = try ConversationMerge.merge([next, right]).data }
            #expect(right == reference, "right fold \(order)", sourceLocation: sourceLocation)
        }
        // Idempotence: with itself, with any input again, and re-normalizing.
        #expect(try ConversationMerge.merge([reference, reference]).data == reference, sourceLocation: sourceLocation)
        #expect(try ConversationMerge.normalize(reference) == reference, sourceLocation: sourceLocation)
        for file in files {
            #expect(try ConversationMerge.merge([reference, file]).data == reference, sourceLocation: sourceLocation)
        }
        return reference
    }

    @Test
    func `headers must match, the smaller header bytes win, and a file without a readable header takes the other header`() throws {
        let a = try Self.file([Self.message("m1", parent: nil, ms: 1, text: "a")])
        let otherHeader = #"{"cwd":"","id":"merge-session","timestamp":"2025-12-15T00:00:00.000Z","type":"session","version":3,"x":1}"#
        let b = try Self.file([Self.message("m2", parent: "m1", ms: 2, text: "b")], header: otherHeader)
        let merged = try Self.expectAlgebra([a, b])
        // "," (0x2C) sorts before "}" (0x7D): the header with the extra field has the smaller bytes.
        #expect(FDConv.lines(merged).first == otherHeader)
        let foreign = try Self.file([], header: #"{"cwd":"","id":"other","timestamp":"2025-12-15T00:00:00.000Z","type":"session","version":3}"#)
        #expect(throws: ConversationMerge.MergeError.headerMismatch(["merge-session", "other"])) { try ConversationMerge.merge([a, foreign]) }
        // Review item 2: a side whose first line is missing or broken (parsing drops the bad line) does not block the
        // merge: its entries merge under the other side's header, in either order. Only when no side has one is it an error.
        let headless = Data((try ConversationLine(encoding: Self.message("x", parent: nil, ms: 1, text: "x")).raw) + Data([0x0A]))
        let brokenHeader = Data(#"{"cwd":"","id":"merge-sess"#.utf8) + Data([0x0A]) + headless
        #expect(ConversationFileContents.parse(brokenHeader).header == nil && ConversationFileContents.parse(brokenHeader).skippedLineNumbers == [1])
        for damaged in [headless, brokenHeader] {
            let repaired = try Self.expectAlgebra([a, damaged])
            #expect(FDConv.lines(repaired).first == Self.header)
            #expect(Set(Self.ids(repaired)) == ["m1", "x"])
            #expect(try ConversationMerge.merge([damaged, a]).data == repaired)
        }
        #expect(throws: ConversationMerge.MergeError.missingHeader) { try ConversationMerge.merge([headless, brokenHeader]) }
        #expect(throws: ConversationMerge.MergeError.missingHeader) { try ConversationMerge.merge([headless]) }
        // A header alone with a headless side from another session cannot be told apart: the header decides.
        #expect(throws: ConversationMerge.MergeError.headerMismatch(["merge-session", "other"])) { try ConversationMerge.merge([a, headless, foreign]) }
    }

    @Test
    func `per id the erased entry wins, then fd.rev, then fd.pts, then larger bytes`() throws {
        let base = Self.message("m", parent: nil, ms: 5, text: "base", rev: 10, pts: 1)
        let higherRev = Self.message("m", parent: nil, ms: 5, text: "rev", rev: 11, pts: 1)
        let higherPts = Self.message("m", parent: "p", ms: 5, text: "pts", rev: 10, pts: 4)
        let biggerBytes = Self.message("m", parent: nil, ms: 5, text: "zzz", rev: 10, pts: 1)
        func winner(_ entries: [ConversationEntry], erase: Int? = nil) throws -> ConversationJSON? {
            var files = try entries.map { try Self.file([$0]) }
            if let erase { files[erase] = ConversationErasure.erase(ids: ["m"], rev: 1, in: files[erase]) }
            let merged = try Self.expectAlgebra(files)
            return FDConv.entry(merged, id: "m")
        }
        #expect(try winner([base, higherRev])?["message"]?["content"]?.arrayValue?.first?["text"] == .string("rev"))
        #expect(try winner([base, higherPts])?["message"]?["content"]?.arrayValue?.first?["text"] == .string("pts"))
        #expect(try winner([base, biggerBytes])?["message"]?["content"]?.arrayValue?.first?["text"] == .string("zzz"))
        // Erased beats a higher rev, even with an older deletion rev.
        let erased = try winner([base, higherRev, higherPts], erase: 0)
        #expect(erased?["fd"]?["erased"] == .bool(true) && erased?["message"]?["content"] == .array([]))
    }

    @Test
    func `order is topological with timestamp and id ties, orphans start as roots and attach when the parent arrives`() throws {
        let child = Self.message("c", parent: "p", ms: 1, text: "child")
        let late = Self.message("a", parent: nil, ms: 9, text: "late root")
        let early = Self.message("b", parent: nil, ms: 0, text: "early root")
        let tieB = Self.message("t2", parent: "b", ms: 3, text: "tie")
        let tieA = Self.message("t1", parent: "b", ms: 3, text: "tie")
        let parent = Self.message("p", parent: "a", ms: 10, text: "parent")
        let withoutParent = try Self.expectAlgebra([try Self.file([late, child, tieB]), try Self.file([early, tieA])])
        #expect(Self.ids(withoutParent) == ["b", "c", "t1", "t2", "a"])
        let complete = try Self.expectAlgebra([withoutParent, try Self.file([parent])])
        // The child now waits for its parent even though its own timestamp is earlier.
        #expect(Self.ids(complete) == ["b", "t1", "t2", "a", "p", "c"])
        let tree = ConversationTree(data: complete)
        #expect(tree.path(to: "c").map(\.id) == ["a", "p", "c"])
    }

    @Test
    func `unreadable lines are dropped while merging and unknown entries survive byte for byte`() throws {
        let unknown = #"{"id":"u","parentId":"m1","timestamp":"2025-12-15T00:00:00.002Z","type":"future_kind","weird":{"b":1,"a":2}}"#
        var a = try Self.file([Self.message("m1", parent: nil, ms: 1, text: "a")])
        a.append(Data((unknown + "\n{broken\n").utf8))
        let b = try Self.file([Self.message("m2", parent: "m1", ms: 3, text: "b")])
        let result = try ConversationMerge.merge([a, b])
        #expect(result.droppedLineCount == 1)
        #expect(FDConv.lines(result.data).contains(unknown))
        _ = try Self.expectAlgebra([a, b])
    }

    @Test
    func `erasing rewrites only the erased lines and keeps tool calls of a deleted assistant`() throws {
        let call = PIToolCallContent(id: "call-1", name: "search", arguments: .object([:]), fd: BlockFD(argumentsText: "{}"))
        let assistant = ConversationEntry(
            id: "a1", parentId: nil, timestamp: Self.ts(1), fd: EntryFD(rev: 3),
            body: .message(.assistant(PIAssistantMessage(
                content: [.thinking(PIThinkingContent(thinking: "why")), .text(PITextContent(text: "doc")), .toolCall(call)],
                api: "x", provider: "y", model: "z", stopReason: "toolUse", timestamp: 1, fd: MessageFD(modelId: "m", toolCallGroup: "g"),
            ))),
        )
        let other = Self.message("u1", parent: "a1", ms: 2, text: "keep")
        let file = try Self.file([assistant, other])
        let erased = ConversationErasure.erase(ids: ["a1"], rev: 99, in: file)
        let line = try #require(FDConv.entry(erased, id: "a1"))
        #expect(line["fd"] == .object(["erased": .bool(true), "rev": .int(99)]))
        #expect(line["message"]?["content"]?.arrayValue?.map { $0["type"] } == [.string("toolCall")])
        #expect(line["message"]?["fd"] == .object(["toolCallGroup": .string("g")]))
        // The model stays, so pi's model on this branch does not reset to an empty one.
        #expect(line["message"]?["api"] == .string("x") && line["message"]?["provider"] == .string("y") && line["message"]?["model"] == .string("z"))
        #expect(FDConv.lines(erased)[2] == FDConv.lines(file)[2])
        let dropped = ConversationErasure.erase(ids: ["a1"], rev: 99, in: file, dropToolCalls: ["a1"])
        #expect(FDConv.entry(dropped, id: "a1")?["message"]?["content"] == .array([]))
        // Two devices erasing the same entry at the same time write the same bytes.
        #expect(ConversationErasure.erase(ids: ["a1"], rev: 99, in: file) == erased)
    }

    @Test
    func `a file that says the largest change number there is can still be changed`() throws {
        let kept = PIToolCallContent(id: "kept", name: "search", arguments: .object([:])), gone = PIToolCallContent(id: "gone", name: "search", arguments: .object([:]))
        let assistant = ConversationEntry(
            id: "a1", parentId: nil, timestamp: Self.ts(1), fd: EntryFD(rev: .max),
            body: .message(.assistant(PIAssistantMessage(content: [.toolCall(kept), .toolCall(gone)], api: "", provider: "", model: "", stopReason: "toolUse", timestamp: 1))),
        )
        let erased = try ConversationErasure.erase(ids: [], rev: 99, in: Self.file([assistant]), calls: ["a1": ["gone"]])
        let line = try #require(FDConv.entry(erased, id: "a1"))
        #expect(line["message"]?["content"]?.arrayValue?.map { $0["id"] } == [.string("kept")])
        #expect(line["fd"]?["rev"] == .int(.max))
        #expect(ConversationTimestamp.after(5) == 6 && ConversationTimestamp.after(.max) == .max)
    }

    /// Review rounds 5 and 6: devices erase the same reply at the same time (same `fd.rev` and `fd.pts`) and differ only
    /// in what they could keep: the calls the converter rebuilt from their tool rows (all, some or none) and the model
    /// (from metadata one device had already cleared). The copy that kept more calls wins, whatever its bytes: by bytes
    /// the model's copy (no calls) would beat the empty `api`, a copy with just `call-1` would beat `[call-1, call-2]`
    /// (`]` after `call-1` sorts above `,`), and one with just `call-2` would too. So the results under the reply keep
    /// their calls. With the same number of calls the bytes decide; a later deletion still wins by rev.
    @Test
    func `between erasures of a reply at the same rev, the one that kept more tool calls wins`() throws {
        func reply(api: String, calls: [String]) -> ConversationEntry {
            let blocks = calls.map { PIContentBlock.toolCall(PIToolCallContent(id: $0, name: "search", arguments: .object([:]), fd: BlockFD(argumentsText: "{}"))) }
            return ConversationEntry(
                id: "r", parentId: "u", timestamp: Self.ts(5), fd: EntryFD(rev: 5, pts: 1),
                body: .message(.assistant(PIAssistantMessage(
                    content: [.text(PITextContent(text: "reply"))] + blocks, api: api, provider: api, model: api,
                    stopReason: calls.isEmpty ? "stop" : "toolUse", timestamp: 5, fd: calls.isEmpty ? nil : MessageFD(toolCallGroup: "g"),
                ))),
            )
        }
        func result(_ id: String, call: String, parent: String, ms: Int64) -> ConversationEntry {
            ConversationEntry(
                id: id, parentId: parent, timestamp: Self.ts(ms), fd: EntryFD(rev: ms),
                body: .message(.toolResult(PIToolResultMessage(toolCallId: call, toolName: "search", content: [.text(PITextContent(text: "found \(call)"))], isError: false, timestamp: ms))),
            )
        }
        let user = Self.message("u", parent: nil, ms: 1, text: "question", rev: 1)
        func erased(_ entries: [ConversationEntry], rev: Int64 = 50) throws -> Data { ConversationErasure.erase(ids: ["r"], rev: rev, in: try Self.file([user] + entries)) }
        let both = try erased([reply(api: "", calls: ["call-1", "call-2"]), result("t1", call: "call-1", parent: "r", ms: 6), result("t2", call: "call-2", parent: "t1", ms: 7)])
        let first = try erased([reply(api: "", calls: ["call-1"]), result("t1", call: "call-1", parent: "r", ms: 6)])
        let second = try erased([reply(api: "", calls: ["call-2"]), result("t2", call: "call-2", parent: "r", ms: 7)])
        let none = try erased([reply(api: "openai-completions", calls: [])])
        let bothLine = try #require(FDConv.entry(both, id: "r"))
        for (name, other) in [("call-1 only", first), ("call-2 only", second), ("no calls", none)] {
            let line = try #require(FDConv.entry(other, id: "r"))
            #expect(bothLine.canonicalData().lexicographicallyPrecedes(line.canonicalData()), "by bytes the copy with \(name) would win")
        }
        for files in [[both, first], [both, second], [both, none], [both, first, second], [both, first, second, none]] {
            let merged = try Self.expectAlgebra(files)
            #expect(FDConv.entry(merged, id: "r") == bothLine, "\(files.count) copies")
            let tree = ConversationTree(data: merged)
            #expect(FDConv.orphanToolResults(tree).isEmpty)
            #expect(tree.projection(leafId: "t2").droppedToolResultIds.isEmpty)
        }
        // One call each against none: the copy with a call wins. One call each: the bytes decide (call-2 sorts above).
        #expect(FDConv.entry(try Self.expectAlgebra([first, none]), id: "r") == FDConv.entry(first, id: "r"))
        #expect(FDConv.entry(try Self.expectAlgebra([first, second]), id: "r") == FDConv.entry(second, id: "r"))
        // A later deletion still wins by rev, calls or not.
        let later = try erased([reply(api: "openai-completions", calls: [])], rev: 60)
        #expect(FDConv.entry(try Self.expectAlgebra([both, later]), id: "r")?["message"]?["content"] == .array([]))
    }

    @Test
    func `versions of an erased reply are erased by merging, commutatively, associatively and idempotently`() throws {
        let user = Self.message("u", parent: nil, ms: 1, text: "question", rev: 1)
        let reply = Self.message("r", parent: "u", ms: 5, text: "current", rev: 5, pts: 1, role: "assistant")
        let v1 = Self.message("v1", parent: "u", ms: 2, text: "old one", rev: 5, pts: 1, versionOf: "r", role: "assistant")
        let v1b = Self.message("v1", parent: "u", ms: 2, text: "old one, other device", rev: 5, pts: 1, versionOf: "r", role: "assistant")
        let v1c = Self.message("v1", parent: "x", ms: 2, text: "old one, third device", rev: 5, pts: 1, versionOf: "r", role: "assistant")
        let v2 = Self.message("v2", parent: "u", ms: 3, text: "older", rev: 4, pts: 1, versionOf: "v1", role: "assistant")
        let deviceA = ConversationErasure.erase(ids: ["r"], rev: 50, in: try Self.file([user, reply, v1]))
        let deviceB = try Self.file([user, reply, v1b, v2])
        let deviceC = try Self.file([user, reply, v1c])
        let normalizedA = try ConversationMerge.normalize(deviceA)
        // Inputs mixing raw files, normalized files and earlier merge results.
        let partial = try ConversationMerge.merge([deviceB, deviceC]).data
        let merged = try Self.expectAlgebra([deviceA, deviceB, deviceC])
        #expect(try Self.expectAlgebra([normalizedA, deviceB, deviceC]) == merged)
        #expect(try Self.expectAlgebra([deviceA, partial]) == merged)
        #expect(try Self.expectAlgebra([normalizedA, partial, deviceC]) == merged)
        for id in ["r", "v1", "v2"] {
            #expect(FDConv.entry(merged, id: id)?["fd"]?["erased"] == .bool(true), "\(id) erased")
        }
        #expect(FDConv.entry(merged, id: "v1")?["fd"]?["erasedBy"] == .string("r"))
        #expect(FDConv.entry(merged, id: "v2")?["fd"]?["erasedBy"] == .string("v1"))
        #expect(FDConv.entry(merged, id: "u")?["fd"]?["erased"] == nil)
        // A direct deletion of a version is not undone by the closure stub of another device.
        let erasedVersion = ConversationErasure.erase(ids: ["v1"], rev: 60, in: deviceB)
        let both = try Self.expectAlgebra([deviceA, erasedVersion, deviceC])
        #expect(FDConv.entry(both, id: "v1")?["fd"]?["erasedBy"] == nil && FDConv.entry(both, id: "v1")?["fd"]?["erased"] == .bool(true))
        // Without the reply's deletion the versions stay.
        let live = try Self.expectAlgebra([deviceB, deviceC])
        #expect(FDConv.entry(live, id: "v1")?["fd"]?["erased"] == nil)
    }

    /// Random concurrent appends and erasures on two or three devices, exchanged repeatedly and out of order.
    @Test
    func `randomized devices converge without losing, duplicating or resurrecting entries`() throws {
        var totalMerges = 0
        for seed in UInt64(1) ... 60 {
            var rng = SeededGenerator(seed: seed)
            let deviceCount = Int.random(in: 2 ... 3, using: &rng)
            let empty = Data((Self.header + "\n").utf8)
            var files = Array(repeating: empty, count: deviceCount)
            var history: [[Data]] = Array(repeating: [empty], count: deviceCount)
            var created: Set<String> = []
            var erased: Set<String> = []
            var clock: Int64 = 0
            var counter = 0
            for _ in 0 ..< 30 {
                let device = Int.random(in: 0 ..< deviceCount, using: &rng)
                let contents = ConversationFileContents.parse(files[device])
                let existing = contents.lines.compactMap(\.id)
                clock += Int64.random(in: 0 ... 3, using: &rng)
                switch Int.random(in: 0 ..< 10, using: &rng) {
                case 0 ..< 5:
                    counter += 1
                    let shared = Int.random(in: 0 ..< 6, using: &rng) == 0
                    let id = shared ? "shared-\(Int.random(in: 0 ..< 3, using: &rng))" : "d\(device)-\(counter)"
                    let parent = existing.isEmpty || Int.random(in: 0 ..< 8, using: &rng) == 0 ? nil : existing.randomElement(using: &rng)
                    let parentMs = parent.flatMap { id in contents.lines.first { $0.id == id }?.timestampMilliseconds }.map { $0 - 1_765_756_800_000 }
                    let ms = max(clock, (parentMs ?? -1) + 1)
                    let isVersion = !existing.isEmpty && Int.random(in: 0 ..< 4, using: &rng) == 0
                    let entry = Self.message(
                        id, parent: parent, ms: ms, text: "text \(seed)-\(counter)", rev: Int64.random(in: 0 ... 2, using: &rng),
                        pts: parentMs, versionOf: isVersion ? existing.randomElement(using: &rng) : nil, role: isVersion ? "assistant" : "user",
                    )
                    files[device] = try ConversationFileWriter.appending(entry, to: files[device])
                    created.insert(id)
                case 5 ..< 7:
                    guard let target = existing.randomElement(using: &rng) else { continue }
                    files[device] = ConversationErasure.erase(ids: [target], rev: clock, in: files[device])
                    erased.insert(target)
                default:
                    let other = Int.random(in: 0 ..< deviceCount, using: &rng)
                    // Sometimes an old copy arrives late.
                    let incoming = Int.random(in: 0 ..< 3, using: &rng) == 0 ? history[other].randomElement(using: &rng)! : files[other]
                    let inputs = Bool.random(using: &rng) ? [files[device], incoming] : [incoming, files[device]]
                    files[device] = try ConversationMerge.merge(inputs).data
                    totalMerges += 1
                }
                history[device].append(files[device])
            }
            // Spot-check the algebra on snapshots from the run.
            let snapshots = (0 ..< 3).map { _ in history.randomElement(using: &rng)!.randomElement(using: &rng)! }
            _ = try Self.expectAlgebra(snapshots)
            // Everyone exchanges everything, in a random order, twice.
            for _ in 0 ..< 2 {
                for device in 0 ..< deviceCount {
                    let inputs = ([files[device]] + files).shuffled(using: &rng)
                    files[device] = try ConversationMerge.merge(inputs).data
                    totalMerges += 1
                }
            }
            for device in 1 ..< deviceCount { #expect(files[device] == files[0], "seed \(seed): device \(device) did not converge") }
            let final = ConversationFileContents.parse(files[0])
            let ids = final.lines.compactMap(\.id)
            #expect(ids.count == Set(ids).count, "seed \(seed): duplicated ids")
            #expect(Set(ids) == created, "seed \(seed): lost or invented entries")
            let byId = Dictionary(uniqueKeysWithValues: final.lines.map { ($0.id!, $0) })
            for id in erased { #expect(byId[id]?.isErased == true, "seed \(seed): \(id) came back") }
            for line in final.lines {
                if let target = line.versionOf, byId[target]?.isErased == true { #expect(line.isErased, "seed \(seed): version \(line.id!) of erased \(target)") }
            }
            #expect(try ConversationMerge.normalize(files[0]) == files[0])
        }
        FDConv.report("fdconv randomized merge: 60 seeds, \(totalMerges) merges")
    }

    @Test
    func `flowdown compaction survives dual-device merge byte for byte and erases deterministically`() throws {
        let sys = PISystemMessage(content: .text("sys"), timestamp: 10)
        let payload = ConversationCompaction(summary: "summary", firstKeptEntryId: "u2", tokensBefore: 4000, tokensAfter: 700, systemMessage: sys)
        let compaction = ConversationEntry(
            id: "c1",
            parentId: "u2",
            timestamp: Self.ts(4),
            body: .custom(customType: ConversationFileFormat.CustomType.compaction, data: try ConversationJSONCoding.encode(payload)),
        )
        let base = [
            Self.message("u1", parent: nil, ms: 1, text: "q1"),
            Self.message("a1", parent: "u1", ms: 2, text: "r1", role: "assistant"),
            Self.message("u2", parent: "a1", ms: 3, text: "q2"),
        ]
        let deviceA = try Self.file(base + [compaction, Self.message("a2", parent: "c1", ms: 5, text: "r2", role: "assistant")])
        let deviceB = try Self.file(base + [Self.message("a2b", parent: "u2", ms: 6, text: "r2b", role: "assistant")])
        let merged = try Self.expectAlgebra([deviceA, deviceB])
        #expect(FDConv.entry(merged, id: "c1") == FDConv.entry(deviceA, id: "c1"))
        #expect(ConversationTree(data: merged).path(to: "a2").map(\.id) == ["u1", "a1", "u2", "c1", "a2"])

        let erasedA = ConversationErasure.erase(ids: ["c1"], rev: 99, in: deviceA)
        let erasedC1 = try #require(FDConv.entry(erasedA, id: "c1"))
        #expect(erasedC1["customType"] == .string("flowdown.compaction"))
        #expect(erasedC1["data"] == nil)
        #expect(erasedC1["fd"]?["erased"] == .bool(true))
        let erasedMerged = try Self.expectAlgebra([erasedA, deviceA, deviceB])
        #expect(FDConv.entry(erasedMerged, id: "c1") == erasedC1)
    }
}
