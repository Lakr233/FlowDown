import Foundation
@testable import Storage
import Testing

/// Shared helpers for the `.fdconv` suites: deterministic legacy rows, a seeded generator, the output folder the
/// `fdconv` airbuild entry collects, and the fixture databases from fd6-seed.
enum FDConv {
    /// Sample packages and projection dumps; the `fdconv` entry copies this folder into its artifacts.
    static let outputRoot = URL(fileURLWithPath: "/tmp/fdconv-out", isDirectory: true)

    /// The result lines of the fdconv tests, one test process per file: CI shows this file, because xcbeautify drops
    /// what tests print.
    static let summaryURL: URL = {
        try? FileManager.default.createDirectory(at: outputRoot, withIntermediateDirectories: true)
        let url = outputRoot.appendingPathComponent("summary.log")
        try? Data().write(to: url)
        return url
    }()

    private static let summaryLock = NSLock()

    /// Prints a result line and appends it to `summaryURL`. The test plan runs one test at a time (and the suites that
    /// change app-wide state hold `GlobalAppStateGate`); the lock only keeps lines whole should that ever change.
    static func report(_ line: String) {
        print(line)
        summaryLock.lock()
        defer { summaryLock.unlock() }
        guard let handle = try? FileHandle(forWritingTo: summaryURL) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: Data((line + "\n").utf8))
    }

    static func outputDirectory(_ name: String) -> URL {
        let url = outputRoot.appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Fixture databases (`<dir>/{seed,large}/…`): copied to /tmp by the `fdconv` entry, or found in the source tree at
    /// `.airbuild/fd6-fixtures` (where fd6-seed puts them; outside git) or the git-ignored `.fd6-fixtures`. Nil when
    /// absent: the seed is then generated in the test process, and the large library test skips.
    static func fixtureDirectory(_ name: String) -> URL? {
        let sourceRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let candidates = [
            URL(fileURLWithPath: "/tmp/fdconv-fixtures", isDirectory: true).appendingPathComponent(name, isDirectory: true),
            sourceRoot.appendingPathComponent(".airbuild/fd6-fixtures", isDirectory: true).appendingPathComponent(name, isDirectory: true),
            sourceRoot.appendingPathComponent(".fd6-fixtures", isDirectory: true).appendingPathComponent(name, isDirectory: true),
        ]
        return candidates.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    static func write(_ converted: ConvertedConversation, to directory: URL) throws {
        try converted.write(toRoot: directory)
    }

    /// Writes a sample package and its projection dump under `samples/<name>/` for the artifact and the pi check.
    @discardableResult
    static func export(_ name: String, jsonl: Data, attachments: [String: Data] = [:], conversationId: String, creationMilliseconds: Int64) throws -> URL {
        let root = outputDirectory("samples").appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.removeItem(at: root)
        let package = ConversationPackage.packageURL(root: root, conversationId: conversationId, creationMilliseconds: creationMilliseconds)
        try ConversationPackage.write(jsonl: jsonl, attachments: attachments, to: package)
        try writeProjectionDump(ConversationTree(data: jsonl), packageURL: package)
        return package
    }

    @discardableResult
    static func export(_ name: String, _ converted: ConvertedConversation) throws -> URL {
        try export(name, jsonl: converted.jsonl, attachments: converted.attachments, conversationId: converted.conversationId, creationMilliseconds: converted.creationMilliseconds)
    }

    /// Writes `<package>.projection.json` next to a package: what our projection gives, for the pi comparison script.
    static func writeProjectionDump(_ tree: ConversationTree, packageURL: URL) throws {
        let projection = tree.projection()
        let path = tree.path(to: projection.leafId)
        let dump: ConversationJSON = .object([
            "leafId": projection.leafId.map(ConversationJSON.string) ?? .null,
            "pathIds": .array(path.map { .string($0.id) }),
            "contextEntryIds": .array(projection.entries.map { .string($0.entry.id) }),
            "unpairedMessages": .array(projection.unpairedMessages),
            "messages": .array(projection.messages),
            "droppedToolCallIds": .array(projection.droppedToolCallIds.map(ConversationJSON.string)),
            "droppedToolResultIds": .array(projection.droppedToolResultIds.map(ConversationJSON.string)),
            "hollowAssistantIds": .array(projection.hollowAssistantIds.map(ConversationJSON.string)),
            // What we expect of pi: whether opening the file at its last line takes FlowDown's branch (the check
            // compares this with what pi does, and counts the files where it does not), and the two paths compared,
            // as ids without erased and side entries (the check computes them the same way from pi's path).
            "piLastLineOnActiveBranch": .bool(piLastLinePath(tree) == livePath(tree)),
            "piLastLinePathIds": .array(piLastLinePath(tree).map(ConversationJSON.string)),
            "livePathIds": .array(livePath(tree).map(ConversationJSON.string)),
            "title": tree.title.map(ConversationJSON.string) ?? .null,
        ])
        let url = packageURL.deletingLastPathComponent().appendingPathComponent(packageURL.lastPathComponent + ".projection.json")
        try dump.canonicalData().write(to: url, options: .atomic)
    }

    /// Tool results (not erased) without their call: the closest assistant above them on their own branch that takes
    /// part in the context (not erased, or erased with its calls kept) does not carry a toolCall with their
    /// `toolCallId`, or the id is empty. Pairing is by position (review item 3), so a call further up does not count.
    /// A converted file has none (Ato 5198).
    static func orphanToolResults(_ tree: ConversationTree) -> [String] {
        var orphans: [String] = []
        for entry in tree.entries where !entry.isErased {
            guard case let .message(.toolResult(result)) = entry.body else { continue }
            var found = false
            var seen: Set<String> = []
            var current = entry.parentId.flatMap { tree.entry(id: $0) }
            while let node = current, seen.insert(node.id).inserted {
                if ConversationTree.isInContext(node), case let .message(.assistant(message)) = node.body {
                    found = message.content.contains { block in
                        if case let .toolCall(call) = block { return call.id == result.toolCallId }
                        return false
                    }
                    break
                }
                current = node.parentId.flatMap { tree.entry(id: $0) }
            }
            if !found || result.toolCallId.isEmpty { orphans.append(entry.id) }
        }
        return orphans
    }

    /// The ids pi's path has when pi opens the file (the last line is the leaf), without erased and side entries: what
    /// must equal FlowDown's active path without them.
    static func piLastLinePath(_ tree: ConversationTree) -> [String] {
        tree.path(to: tree.lines.last?.id).filter { !$0.isErased && !ConversationTree.isSideEntry($0) }.map(\.id)
    }

    static func livePath(_ tree: ConversationTree) -> [String] {
        tree.activePath.filter { !$0.isErased && !ConversationTree.isSideEntry($0) }.map(\.id)
    }

    static func lines(_ data: Data) -> [String] {
        String(decoding: data, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
    }

    static func json(_ text: String) throws -> ConversationJSON { try ConversationJSON.parse(text) }

    static func entry(_ data: Data, id: String) -> ConversationJSON? {
        ConversationFileContents.parse(data).lines.first { $0.id == id }?.json
    }

    static func metadata(_ fields: [String: Any]) -> Data {
        // The app writes metadata with JSONSerialization (`writeMetadata`).
        (try? JSONSerialization.data(withJSONObject: fields, options: [.fragmentsAllowed])) ?? Data()
    }

    static func metadataValue(_ row: LegacyMessageRow, _ key: String) -> Any? {
        row.metadata.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?[key]
    }

    static func toolRequest(id: String, name: String, args: String) -> [String: Any] {
        ["id": id, "name": name, "args": args]
    }

    static let models: LegacyConversationConverter.ModelLookup = { id in
        switch id {
        case "cloud-model": LegacyModelInfo(model: "deepseek-chat", provider: "api.deepseek.com", api: "openai-completions")
        case "responses-model": LegacyModelInfo(model: "gpt-5", provider: "api.openai.com", api: "openai-responses")
        case "mlx-local": LegacyModelInfo(model: "Qwen3-4B", provider: LegacyModelInfo.localProvider, api: "")
        default: nil
        }
    }
}

/// SplitMix64: a small seeded generator so randomized tests repeat exactly.
struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// Builds legacy rows with fixed ids and times, shaped like the rows the app (and older app versions) wrote.
struct LegacyFactory {
    let conversationId: String
    let base: Date
    private(set) var messages: [LegacyMessageRow] = []
    private(set) var attachments: [LegacyAttachmentRow] = []
    var conversation: LegacyConversationRow
    private var tick = 0

    init(conversationId: String = "6F2B9C1A-0D3E-4F5A-8B7C-1234567890AB", base: Date = Date(timeIntervalSince1970: 1_765_785_867.123), title: String = "Legacy Conversation") {
        self.conversationId = conversationId
        self.base = base
        conversation = LegacyConversationRow(objectId: conversationId, title: title, creation: base, modified: base.addingTimeInterval(3600))
    }

    var snapshot: LegacyConversationSnapshot { LegacyConversationSnapshot(conversation: conversation, messages: messages, attachments: attachments) }

    static func id(_ n: Int, prefix: String = "0000AAAA") -> String {
        let hex = String(n, radix: 16, uppercase: true)
        return "\(prefix)-0000-4000-8000-" + String(repeating: "0", count: max(0, 12 - hex.count)) + hex
    }

    /// The next creation time: one second after the previous row.
    mutating func nextDate() -> Date {
        tick += 1
        return base.addingTimeInterval(Double(tick))
    }

    @discardableResult
    mutating func add(
        _ role: String, _ document: String = "", id: String? = nil, reasoning: String = "", thinking: Double = 0, fold: Bool = false,
        metadata: [String: Any]? = nil, toolStatus: Message.ToolStatus = .init(), webSearch: Message.WebSearchStatus? = nil,
        removed: Bool = false, modifiedOffset: Double = 10, at date: Date? = nil,
    ) -> String {
        let creation = date ?? nextDate()
        let objectId = id ?? Self.id(messages.count + 1)
        // `init()` gives the statuses random ids: fixed per row here, so two factories built alike convert to the same bytes.
        var status = toolStatus
        status.id = UUID(uuidString: Self.id(messages.count + 1, prefix: "0000CCCC"))!
        var search = webSearch ?? Message.WebSearchStatus()
        if webSearch == nil { search.id = UUID(uuidString: Self.id(messages.count + 1, prefix: "0000DDDD"))! }
        messages.append(LegacyMessageRow(
            objectId: objectId, creation: creation, modified: creation.addingTimeInterval(modifiedOffset), role: role,
            thinkingDuration: thinking, reasoningContent: reasoning, isThinkingFold: fold, document: document,
            webSearchStatus: search, toolStatus: status, removed: removed, metadata: metadata.map(FDConv.metadata),
        ))
        return objectId
    }

    /// An attachment row, by default one second after the previous row. Its rowid is its place in the insertion order,
    /// as a database gives it (`ConversationRequestParityTests.insert` inserts the rows in this order).
    @discardableResult
    mutating func attach(
        to messageId: String, type: String, name: String, image: Data = Data(), preview: Data = Data(), text: String = "",
        suffix: String = "", removed: Bool = false, id: String? = nil, at date: Date? = nil,
    ) -> String {
        let creation = date ?? nextDate()
        let objectId = id ?? Self.id(attachments.count + 1, prefix: "0000BBBB")
        attachments.append(LegacyAttachmentRow(
            objectId: objectId, messageId: messageId, type: type, name: name, storageSuffix: suffix, previewImageData: preview,
            imageRepresentation: image, representedDocument: text, removed: removed, creation: creation, modified: creation.addingTimeInterval(5),
            rowId: Int64(attachments.count + 1),
        ))
        return objectId
    }

    mutating func update(_ id: String, _ change: (inout LegacyMessageRow) -> Void) {
        guard let index = messages.firstIndex(where: { $0.objectId == id }) else { return }
        change(&messages[index])
    }

    /// Soft-deletes like `markMessagesDeleted` + `clearRemovedContent`: removed, modified bumped, payload and metadata cleared.
    mutating func remove(_ id: String, at date: Date, clearMetadata: Bool = true) {
        update(id) { row in
            row.removed = true
            row.modified = date
            row.document = ""
            row.reasoningContent = ""
            row.webSearchStatus = .init()
            row.toolStatus = .init()
            if clearMetadata { row.metadata = nil }
        }
        for index in attachments.indices where attachments[index].messageId == id {
            attachments[index].removed = true
            attachments[index].modified = date
            attachments[index].imageRepresentation = Data()
            attachments[index].previewImageData = Data()
            attachments[index].representedDocument = ""
        }
    }

    mutating func drop(_ id: String) { messages.removeAll { $0.objectId == id } }

    mutating func replaceAttachments(_ change: (inout LegacyAttachmentRow) -> Void) {
        for index in attachments.indices { change(&attachments[index]) }
    }

    // MARK: Sample Bytes

    static let png: Data = {
        var bytes: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        bytes += Array("fdconv-test-png".utf8)
        return Data(bytes)
    }()

    static let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0] + Array("fdconv-test-jpeg".utf8))
    static let previewJPEG = Data([0xFF, 0xD8, 0xFF, 0xDB] + Array("fdconv-test-preview".utf8))
    static let m4a = Data([0x00, 0x00, 0x00, 0x20] + Array("ftypM4A ".utf8) + Array("fdconv-test-audio".utf8))
}
