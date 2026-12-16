import Foundation
@testable import Storage
import Testing

/// What the view shows at each leaf, worked out in one walk from the roots (`.sharedWalk`), against the view built once
/// per leaf as step 1 did (`.viewPerLeaf`): the same leaf, branches and active leaf on every tree, and the walk's
/// deepest shown entry equals `shownEntries(on:)` at every entry.
@Suite
struct ConversationTreeIndexingTests {
    typealias M = ConversationMergeTests
    typealias T = ConversationTreeTests

    /// Both ways of indexing give the same leaf, branch and rank per entry and the same active leaf.
    static func expectSameIndexing(_ file: Data, _ label: String = "", sourceLocation: SourceLocation = #_sourceLocation) {
        let tree = ConversationTree(data: file)
        let walked = tree.indexBranches(.sharedWalk)
        let perLeaf = tree.indexBranches(.viewPerLeaf)
        #expect(walked.leaf == perLeaf.leaf, "\(label)", sourceLocation: sourceLocation)
        #expect(walked.leads == perLeaf.leads, "\(label)", sourceLocation: sourceLocation)
        #expect(walked.rank == perLeaf.rank, "\(label)", sourceLocation: sourceLocation)
        #expect(walked.activeLeaf == perLeaf.activeLeaf, "\(label)", sourceLocation: sourceLocation)
    }

    /// The walk's depth and deepest shown entry at every entry it reaches, against `path(to:)` and `shownEntries(on:)`.
    static func expectWalkMatchesViews(_ file: Data, _ label: String = "", sourceLocation: SourceLocation = #_sourceLocation) {
        let tree = ConversationTree(data: file)
        var lastPosition: [String: Int] = [:]
        for (position, entry) in tree.entries.enumerated() { lastPosition[entry.id] = position }
        let canonical = tree.entries.indices.filter { lastPosition[tree.entries[$0].id] == $0 }
        func isRoot(_ position: Int) -> Bool {
            guard let parent = tree.entries[position].parentId, let index = lastPosition[parent] else { return true }
            return index == position
        }
        var leaves = [Bool](repeating: false, count: tree.entries.count)
        for position in canonical { leaves[position] = true }
        let walked = tree.deepestShownDepths(byRank: canonical, isRoot: isRoot, leaves: leaves)
        for position in canonical where walked.depth[position] >= 0 {
            let path = tree.path(to: tree.entries[position].id)
            #expect(walked.depth[position] == path.count - 1, "\(label)", sourceLocation: sourceLocation)
            let shown = Set(tree.shownEntries(on: path).map(\.entry.id))
            let deepest = path.lastIndex { shown.contains($0.id) } ?? -1
            #expect(walked.deepest[position] == deepest, "\(label), entry \(tree.entries[position].id)", sourceLocation: sourceLocation)
        }
    }

    // MARK: Random Trees

    struct Random {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }

        mutating func int(_ range: Range<Int>) -> Int { range.lowerBound + Int(next() % UInt64(range.count)) }
        mutating func chance(_ p: Double) -> Bool { Double(next() % 1_000_000) / 1_000_000 < p }
        mutating func pick<E>(_ items: [E]) -> E { items[int(0 ..< items.count)] }
    }

    static func toolCalls(_ ids: [String]) -> [PIContentBlock] {
        ids.map { .toolCall(PIToolCallContent(id: $0, name: "tool", arguments: .object([:]), fd: BlockFD(argumentsText: "{}"))) }
    }

    /// A random file: messages of every role, tool calls and results with ids reused across turns (and empty ids),
    /// context edits (null, text, and blocks holding tool calls) aimed at any entry, side entries, selects, erased
    /// entries (with and without their calls), parents that come later in the file or are missing, cycles and ids
    /// written twice.
    static func randomFile(seed: UInt64, count: Int) throws -> Data {
        var random = Random(state: seed)
        let calls = ["c0", "c1", "c2", ""]
        var entries: [ConversationEntry] = []
        var ids: [String] = []
        var erased: Set<String> = []
        var dropCalls: Set<String> = []
        for index in 0 ..< count {
            var id = "n\(index)"
            if !ids.isEmpty, random.chance(0.01) { id = random.pick(ids) }
            var parent: String?
            if !ids.isEmpty, !random.chance(0.04) { parent = random.chance(0.6) ? ids.last : random.pick(ids) }
            if random.chance(0.02) { parent = "n\(random.int(0 ..< count + 3))" }
            let ms = Int64(random.int(1 ..< 3 * count))
            let pickedCalls = (0 ..< random.int(1 ..< 3)).map { _ in random.pick(calls) }
            let target = ids.isEmpty ? id : random.pick(ids)
            let replacement: ConversationContextReplacement? = switch random.int(0 ..< 4) {
            case 0: nil
            case 1: ConversationContextReplacement(content: .text("edited \(index)"))
            case 2: ConversationContextReplacement(content: .blocks(Self.toolCalls(pickedCalls)))
            default: ConversationContextReplacement(content: .blocks([.text(PITextContent(text: "edited \(index)"))] + Self.toolCalls(pickedCalls)))
            }
            let assistantCalls = random.chance(0.4) ? pickedCalls : []
            let resultCall = random.pick(calls)
            let role = random.chance(0.5) ? "assistant" : "user"
            let entry: ConversationEntry = switch random.int(0 ..< 100) {
            case 0 ..< 16:
                M.message(id, parent: parent, ms: ms, text: "user \(index)")
            case 16 ..< 30:
                T.assistant(id, parent: parent, ms: ms, text: "reply \(index)", calls: assistantCalls)
            case 30 ..< 40:
                T.callOnly(id, parent: parent, ms: ms, calls: pickedCalls)
            case 40 ..< 56:
                T.result(id, parent: parent, ms: ms, call: resultCall)
            case 56 ..< 70:
                T.entry(id, parent: parent, ms: ms, .contextEdit(targetId: target, replacement: replacement))
            case 70 ..< 75:
                T.custom(id, parent: parent, ms: ms, type: ConversationFileFormat.CustomType.select)
            case 75 ..< 80:
                T.custom(id, parent: parent, ms: ms, type: ConversationFileFormat.CustomType.hint, data: .object(["text": .string("hint")]))
            case 80 ..< 84:
                T.entry(id, parent: parent, ms: ms, .label(targetId: target, label: "x"))
            case 84 ..< 87:
                T.entry(id, parent: parent, ms: ms, .sessionInfo(name: "title \(index)"))
            case 87 ..< 90:
                T.custom(id, parent: parent, ms: ms, type: ConversationFileFormat.CustomType.meta, data: .object(["isFavorite": .bool(true)]))
            case 90 ..< 94:
                T.entry(id, parent: parent, ms: ms, .modelChange(provider: "p", modelId: "m\(index)"))
            default:
                M.message(id, parent: parent, ms: ms, text: "again \(index)", role: role)
            }
            entries.append(entry)
            if !ids.contains(id) { ids.append(id) }
            if random.chance(0.12) {
                erased.insert(id)
                if random.chance(0.5) { dropCalls.insert(id) }
            }
        }
        let file = try M.file(entries)
        return erased.isEmpty ? file : ConversationErasure.erase(ids: erased, rev: 1, in: file, dropToolCalls: dropCalls)
    }

    @Test
    func `random trees: the walk and a view per leaf give the same leaves, branches and active leaf`() throws {
        for seed in UInt64(1) ... 400 {
            let file = try Self.randomFile(seed: seed, count: seed <= 300 ? 24 : 160)
            Self.expectSameIndexing(file, "seed \(seed)")
            Self.expectWalkMatchesViews(file, "seed \(seed)")
        }
    }

    /// Hand-made shapes where the view at a leaf depends on what is below an entry: an edit below its target, a result
    /// below a reply that holds only calls, an edit that swaps a reply's calls, a parent cycle (left to the view per leaf).
    @Test
    func `fixed trees: edits below their target, hollow replies, swapped calls and a parent cycle`() throws {
        let base = [
            M.message("u1", parent: nil, ms: 1, text: "q"),
            T.assistant("a1", parent: "u1", ms: 2, text: "first"),
            T.callOnly("x", parent: "u1", ms: 3, calls: ["c1"]),
            T.result("r", parent: "x", ms: 4, call: "c1"),
        ]
        let files: [[ConversationEntry]] = [
            base,
            base + [T.entry("e", parent: "r", ms: 5, .contextEdit(targetId: "r", replacement: nil))],
            base + [T.entry("e", parent: "r", ms: 5, .contextEdit(targetId: "r", replacement: ConversationContextReplacement(content: .text("short"))))],
            // The reply's calls replaced by another id: its result no longer answers anything there.
            base + [T.entry("e", parent: "r", ms: 5, .contextEdit(targetId: "x", replacement: ConversationContextReplacement(content: .blocks(Self.toolCalls(["c9"])))))],
            // Two branches below the edit: one answers the call, one does not.
            base + [
                T.entry("e", parent: "x", ms: 5, .contextEdit(targetId: "u1", replacement: ConversationContextReplacement(content: .text("edited")))),
                T.result("r2", parent: "e", ms: 6, call: "c1"),
                T.result("r3", parent: "e", ms: 7, call: "c7"),
                T.custom("h", parent: "r3", ms: 8, type: ConversationFileFormat.CustomType.hint),
            ],
            // A cycle beside a live root.
            base + [M.message("p", parent: "q", ms: 9, text: "p"), M.message("q", parent: "p", ms: 10, text: "q"), T.entry("e", parent: "p", ms: 11, .contextEdit(targetId: "p", replacement: nil))],
        ]
        for (index, entries) in files.enumerated() {
            let file = try M.file(entries)
            Self.expectSameIndexing(file, "file \(index)")
            Self.expectWalkMatchesViews(file, "file \(index)")
        }
        let nulled = ConversationTree(data: try M.file(files[1]))
        #expect(nulled.activeLeafId == "a1" && nulled.branches(at: "u1").map(\.entryId) == ["a1"])
        let swapped = ConversationTree(data: try M.file(files[3]))
        #expect(swapped.displayItems(leafId: "e").map(\.entry.id) == ["u1"], "x keeps no call that r answers: x is hollow, r is dropped")
        let twoBranches = ConversationTree(data: try M.file(files[4]))
        #expect(twoBranches.branches(at: "e").map(\.entryId) == ["r2", "r3"], "r3 answers nothing, but the hint below it shows")
        #expect(twoBranches.displayItems(leafId: "h").map(\.entry.id) == ["u1", "h"], "x is hollow on that branch, r3 is dropped")
    }

    // MARK: Scale

    /// A long conversation with a context edit every few entries and a retry at each of its last user messages: every
    /// retry is a leaf with edits on its path. Step 1 built the whole view once per such leaf (leaves × depth); the walk
    /// visits each entry once and reads each leaf's view from its end.
    static func scaleFile(turns: Int, retries: Int) throws -> Data {
        var entries: [ConversationEntry] = []
        var parent: String?
        var ms: Int64 = 1
        var userIds: [String] = []
        func add(_ entry: ConversationEntry) {
            entries.append(entry)
            parent = entry.id
            ms += 1
        }
        for turn in 0 ..< turns {
            add(M.message("u\(turn)", parent: parent, ms: ms, text: "question \(turn)"))
            userIds.append("u\(turn)")
            if turn % 3 == 0 {
                add(T.assistant("t\(turn)", parent: parent, ms: ms, text: "looking", calls: ["call_0"]))
                add(T.result("r\(turn)", parent: parent, ms: ms, call: "call_0"))
            }
            add(T.assistant("a\(turn)", parent: parent, ms: ms, text: "answer \(turn)"))
            if turn % 2 == 1 {
                let target = turn % 4 == 1 ? "u\(turn - 1)" : "a\(turn - 1)"
                let replacement = turn % 8 == 7 ? nil : ConversationContextReplacement(content: .text("edited \(turn)"))
                add(T.entry("e\(turn)", parent: parent, ms: ms, .contextEdit(targetId: target, replacement: replacement)))
            }
        }
        // Retries come last in time, so each is the latest entry below its question.
        for (index, user) in userIds.suffix(retries).enumerated() {
            entries.append(T.assistant("retry\(index)", parent: user, ms: ms + Int64(index), text: "another answer \(index)"))
        }
        return try M.file(entries)
    }

    @Test
    func `scale: many leaves below many context edits are indexed in one walk`() throws {
        let tree = ConversationTree(data: try Self.scaleFile(turns: 300, retries: 240))
        #expect(tree.entries.count > 1000)
        let clock = ContinuousClock()
        var walked: (leaf: [Int], leads: [Bool], rank: [Int], activeLeaf: String?)?
        let walkTime = clock.measure { walked = tree.indexBranches(.sharedWalk) }
        var perLeaf: (leaf: [Int], leads: [Bool], rank: [Int], activeLeaf: String?)?
        let perLeafTime = clock.measure { perLeaf = tree.indexBranches(.viewPerLeaf) }
        let shared = try #require(walked)
        let reference = try #require(perLeaf)
        #expect(shared.leaf == reference.leaf && shared.leads == reference.leads && shared.rank == reference.rank)
        #expect(shared.activeLeaf == "retry239" && reference.activeLeaf == "retry239")
        #expect(tree.branches(at: "u299").map(\.entryId) == ["a299", "retry239"])
        print("[ConversationTreeIndexingTests] \(tree.entries.count) entries, 241 leaves below context edits: walk \(walkTime), view per leaf \(perLeafTime)")
        #expect(walkTime < .seconds(2), "one walk: \(walkTime)")
        #expect(walkTime * 4 < perLeafTime, "walk \(walkTime) against a view per leaf \(perLeafTime)")
    }
}
