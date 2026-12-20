@preconcurrency @testable import FlowDown
import Foundation
@testable import Storage
import Testing

/// Review test 7 and the converter on real-shaped data: the fd6-seed databases (`seed`: one conversation per scenario,
/// written by the app's own pipeline; `large`: a library of a few thousand conversations). Without a copy on disk the
/// seed is generated in the test process (`FDSeedGenerated`), so it always runs; the large library is local only, and
/// its test says it skipped.
@Suite(.serialized, .globalAppState)
struct ConversationFixtureTests {
    struct Fixture {
        let reader: LegacySQLiteReader
        let manifest: [String: Any]?
        let directory: URL
    }

    /// Row counts read straight from the database file with SQLite, not through the reader or the snapshot code.
    struct DirectCounts {
        let sqlite: FDSQLite

        init(_ reader: LegacySQLiteReader) throws { sqlite = try FDSQLite(path: reader.databaseLocation.path) }

        func messages(conversation id: String) throws -> Int {
            try sqlite.scalar("SELECT COUNT(*) FROM Message WHERE conversationId = ?", [id]).int
        }

        func attachments(conversation id: String) throws -> Int {
            try sqlite.scalar("SELECT COUNT(*) FROM Attachment WHERE messageId IN (SELECT objectId FROM Message WHERE conversationId = ?)", [id]).int
        }

        /// Rows of every conversation that has a Conversation row (what the snapshots of all conversations hold).
        func totals() throws -> (messages: Int, attachments: Int) {
            let messages = try sqlite.scalar("SELECT COUNT(*) FROM Message WHERE conversationId IN (SELECT objectId FROM Conversation)").int
            let attachments = try sqlite.scalar(
                "SELECT COUNT(*) FROM Attachment WHERE messageId IN (SELECT objectId FROM Message WHERE conversationId IN (SELECT objectId FROM Conversation))",
            ).int
            return (messages, attachments)
        }
    }

    static func databaseDirectory(in root: URL) -> URL? {
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { return nil }
        for case let url as URL in enumerator where url.lastPathComponent == "database.db" {
            return url.deletingLastPathComponent()
        }
        return nil
    }

    static func manifest(in root: URL) -> [String: Any]? {
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { return nil }
        for case let url as URL in enumerator where url.lastPathComponent == "manifest.json" {
            return (try? Data(contentsOf: url)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        }
        return nil
    }

    /// The seed database: the fd6-seed copy when there is one, otherwise generated here. A generation that fails throws.
    @MainActor
    static func openSeed() async throws -> Fixture {
        let root: URL
        if let copy = FDConv.fixtureDirectory("seed") {
            root = copy
        } else {
            root = try await FDSeedGenerated.directory()
        }
        return try #require(try open(root: root, name: "seed"), "no database.db in \(root.path)")
    }

    static func open(_ name: String) throws -> Fixture? {
        guard let root = FDConv.fixtureDirectory(name) else { return nil }
        return try open(root: root, name: name)
    }

    /// Works on a copy: opening a database may migrate it, and the fixture must stay as generated.
    static func open(root: URL, name: String) throws -> Fixture? {
        guard let source = databaseDirectory(in: root) else { return nil }
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent("fdconv-fixture-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: true)
        for file in try FileManager.default.contentsOfDirectory(atPath: source.path) where file.hasPrefix("database.db") && !file.hasSuffix("-shm") {
            try FileManager.default.copyItem(at: source.appendingPathComponent(file), to: copy.appendingPathComponent(file))
        }
        return Fixture(reader: LegacySQLiteReader(databaseDir: copy), manifest: manifest(in: root), directory: copy)
    }

    static func manifestConversations(_ manifest: [String: Any]?) -> [[String: Any]] {
        guard let manifest else { return [] }
        for key in ["conversations", "items", "entries"] {
            if let list = manifest[key] as? [[String: Any]] { return list }
        }
        return []
    }

    static func seconds(_ start: ContinuousClock.Instant) -> Double { seconds(ContinuousClock.now - start) }

    static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }

    static func format(_ value: Double) -> String { String(format: "%.3f", value) }

    /// Checks one converted conversation against its rows. Returns the number of safety-net drops (calls and results the
    /// pairing drops, and hollow assistants it leaves out: a single conversion has none).
    static func verify(_ converted: ConvertedConversation, against snapshot: LegacyConversationSnapshot, sourceLocation: SourceLocation = #_sourceLocation) -> Int {
        guard !converted.isDeleted else { return 0 }
        let contents = ConversationFileContents.parse(converted.jsonl)
        #expect(contents.skippedLineNumbers.isEmpty, sourceLocation: sourceLocation)
        let tree = ConversationTree(contents: contents)
        #expect(FDConv.orphanToolResults(tree).isEmpty, "\(snapshot.conversation.title): tool results without a call", sourceLocation: sourceLocation)
        #expect(FDConv.piLastLinePath(tree) == FDConv.livePath(tree), "\(snapshot.conversation.title): pi's last line is on the active branch", sourceLocation: sourceLocation)
        #expect(tree.entries.count == contents.lines.count, "every line decodes", sourceLocation: sourceLocation)
        var byId: [String: ConversationLine] = [:]
        for line in contents.lines { if let id = line.id { byId[id] = line } }
        #expect(byId.count == contents.lines.count, "ids are unique", sourceLocation: sourceLocation)
        let activeHolderIds = Set(snapshot.messages.compactMap { row -> String? in
            guard !row.removed, row.role == "user",
                  let data = row.metadata,
                  let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  dict["attachment_holder"] as? Bool == true
            else { return nil }
            return row.objectId
        })
        for row in snapshot.messages {
            if activeHolderIds.contains(row.objectId) {
                if let line = byId[row.objectId.lowercased()] {
                    // Standalone orphan holder becomes an assistant record, never a user attachmentHolder.
                    #expect(line.json["message"]?["role"]?.stringValue == "assistant", "\(snapshot.conversation.title): standalone holder \(row.objectId)", sourceLocation: sourceLocation)
                }
                continue
            }
            guard let line = byId[row.objectId.lowercased()] else {
                Issue.record("\(snapshot.conversation.title): no record for \(row.role) \(row.objectId)", sourceLocation: sourceLocation)
                continue
            }
            #expect(line.isErased == row.removed, "\(snapshot.conversation.title): \(row.role) \(row.objectId)", sourceLocation: sourceLocation)
        }
        for line in contents.lines where !line.isErased {
            let isUserHolder = line.json["message"]?["role"]?.stringValue == "user"
                && line.json["message"]?["fd"]?["attachmentHolder"]?.boolValue == true
            #expect(!isUserHolder, "\(snapshot.conversation.title): active user holder remained: \(line.id ?? "")", sourceLocation: sourceLocation)
        }
        let removedMessages = Set(snapshot.messages.filter(\.removed).map(\.objectId))
        for attachment in snapshot.attachments where !attachment.removed && !removedMessages.contains(attachment.messageId) {
            guard ["image", "audio", "text"].contains(attachment.type) else { continue }
            let block: ConversationJSON?
            if activeHolderIds.contains(attachment.messageId) {
                block = contents.lines.filter { !$0.isErased }.compactMap { line -> ConversationJSON? in
                    guard let role = line.json["message"]?["role"]?.stringValue, role == "assistant" || role == "toolResult" else { return nil }
                    return (line.json["message"]?["content"]?.arrayValue ?? []).first { $0["fd"]?["id"]?.stringValue == attachment.objectId }
                }.first
            } else if let owner = byId[attachment.messageId.lowercased()] {
                block = (owner.json["message"]?["content"]?.arrayValue ?? []).first { $0["fd"]?["id"]?.stringValue == attachment.objectId }
            } else {
                continue
            }
            #expect(block != nil, "\(snapshot.conversation.title): attachment \(attachment.name)", sourceLocation: sourceLocation)
            let expected = attachment.type == "text" ? Data(attachment.representedDocument.utf8) : attachment.imageRepresentation
            if let file = block?["fd"]?["file"]?.stringValue {
                #expect(converted.attachments[file] == expected, "\(snapshot.conversation.title): bytes of \(attachment.name)", sourceLocation: sourceLocation)
            } else {
                #expect(expected.isEmpty, sourceLocation: sourceLocation)
            }
        }
        let projection = tree.projection()
        return projection.droppedToolCallIds.count + projection.droppedToolResultIds.count + projection.hollowAssistantIds.count
    }

    // MARK: Seed

    @Test @MainActor
    func `seed database: every conversation converts twice to the same bytes and reads back to its rows`() async throws {
        let fixture = try await Self.openSeed()
        defer {
            fixture.reader.close()
            try? FileManager.default.removeItem(at: fixture.directory)
        }
        let reader = fixture.reader
        let lookup = try reader.legacyModelLookup()
        let ids = try reader.legacyConversationIdentifiers()
        #expect(!ids.isEmpty)
        let direct = try DirectCounts(reader)
        var legacySteps = 0
        let root = FDConv.outputDirectory("seed-packages")
        try? FileManager.default.removeItem(at: root)
        var packages = 0
        var deleted = 0
        var safetyNetDrops = 0
        var lines = 0
        for id in ids {
            let snapshot = try #require(try reader.legacyConversationSnapshot(identifier: id))
            // S1: the snapshot holds every row of the conversation, removed ones included.
            #expect(try snapshot.messages.count == direct.messages(conversation: id), "\(snapshot.conversation.title): message rows")
            #expect(try snapshot.attachments.count == direct.attachments(conversation: id), "\(snapshot.conversation.title): attachment rows")
            let first = try LegacyConversationConverter.convert(snapshot, models: lookup)
            legacySteps += ConversationFileContents.parse(first.jsonl).lines.filter { !$0.isErased && $0.json["customType"]?.stringValue == ConversationFileFormat.CustomType.legacyStep }.count
            let second = try LegacyConversationConverter.convert(snapshot, models: lookup)
            #expect(first.jsonl == second.jsonl && first.attachments == second.attachments, "\(snapshot.conversation.title)")
            if !first.isDeleted { #expect(try ConversationMerge.normalize(first.jsonl) == first.jsonl) }
            safetyNetDrops += Self.verify(first, against: snapshot)
            try first.write(toRoot: root)
            if first.isDeleted {
                deleted += 1
            } else {
                packages += 1
                lines += ConversationFileContents.parse(first.jsonl).lines.count
                try FDConv.writeProjectionDump(ConversationTree(data: first.jsonl), packageURL: root.appendingPathComponent(first.relativePath))
            }
        }
        let listed = Self.manifestConversations(fixture.manifest)
        let listedIds = Set(listed.compactMap { $0["id"] as? String })
        #expect(listedIds.isSubset(of: Set(ids)), "every conversation in the manifest is in the database")
        let coverage = Set(listed.flatMap { $0["coverage"] as? [String] ?? [] })
        #expect(safetyNetDrops == 0, "no call without its result and no result without its call")
        #expect(legacySteps > 0, "the seed has web search rows from before searching was a tool call")
        FDConv.report("fdconv seed: \(ids.count) conversations, \(packages) packages, \(deleted) deletion markers, \(lines) lines, \(legacySteps) legacy steps, safety-net drops \(safetyNetDrops), manifest coverage items \(coverage.count)")
    }

    @Test @MainActor
    func `seed database: requests from the converted files equal today's requests byte for byte`() async throws {
        let fixture = try await Self.openSeed()
        defer {
            fixture.reader.close()
            try? FileManager.default.removeItem(at: fixture.directory)
        }
        var compared = 0
        var keyOrderOnly = 0
        var skipped: [String] = []
        var mismatches: [String] = []
        // Only these two seed conversations carry legacy ungrouped attachment holders whose fake text messages
        // ("Received an image", "Collected 1 attachments from tool ...") are intentionally removed in 6.0; all other
        // 27/29 seed conversations (including "Seed parallel-tools") remain 100% strictly byte-for-byte identical.
        let refactoredHolderSeeds: Set<String> = ["Seed generated-image", "Seed legacy-tool-rows"]
        for id in try fixture.reader.legacyConversationIdentifiers() {
            guard let snapshot = try fixture.reader.legacyConversationSnapshot(identifier: id), !snapshot.conversation.removed else { continue }
            // `buildInitialRequestMessages` asserts on a user row without text that no tool group replays, and on an
            // image it cannot encode for a vision model; a debug host would stop there.
            if let reason = Self.appWouldAssert(snapshot) {
                skipped.append("\(snapshot.conversation.title) (\(reason))")
                continue
            }
            let result = try await ConversationRequestParityTests.compare("seed-\(compared)", snapshot)
            compared += 1
            keyOrderOnly += result.keyOrderOnly
            if refactoredHolderSeeds.contains(snapshot.conversation.title) {
                let directory = FDConv.outputDirectory("parity").appendingPathComponent("seed-\(compared - 1)", isDirectory: true)
                for configuration in ConversationRequestParityTests.Configuration.all {
                    let appBytes = try Data(contentsOf: directory.appendingPathComponent("\(configuration).app.json"))
                    let fileBytes = try Data(contentsOf: directory.appendingPathComponent("\(configuration).file.json"))
                    let strippedApp = Self.strippingLegacyHolderPlaceholders(from: ConversationRequestParityTests.elements(appBytes, sortingSearchResultKeys: true))
                    let fileElements = ConversationRequestParityTests.elements(fileBytes, sortingSearchResultKeys: true)
                    if strippedApp != fileElements {
                        mismatches.append("\(snapshot.conversation.title): \(configuration) differs beyond removed legacy holder placeholders\n  app:  \(strippedApp)\n  file: \(fileElements)")
                    }
                    #expect(!String(decoding: fileBytes, as: UTF8.self).contains("Received an image"), "\(snapshot.conversation.title) \(configuration): no placeholder text")
                }
            } else {
                for mismatch in result.mismatches {
                    mismatches.append("\(snapshot.conversation.title): \(mismatch)")
                }
            }
        }
        for mismatch in mismatches { Issue.record(Comment(rawValue: mismatch)) }
        let configurations = ConversationRequestParityTests.Configuration.all.count
        // The comparison must have run: the seed has 31 conversations, 29 packages and 2 deletion markers, and every
        // package is compared, none skipped. An empty or cut seed, or a skip rule that takes everything, fails here
        // instead of passing with nothing compared.
        let listed = Self.manifestConversations(fixture.manifest).filter { ($0["removed"] as? Bool) != true }.count
        #expect(compared == 29 && compared == listed, "compared \(compared), seed conversations not deleted \(listed)")
        #expect(compared * configurations == 261, "29 conversations x 9 configurations")
        #expect(skipped == [], "skipped \(skipped)")
        FDConv.report("fdconv seed parity: \(compared) conversations x \(configurations) configurations = \(compared * configurations) requests compared byte for byte (expected 29 x 9 = 261), \(keyOrderOnly) identical once the app's unsorted search result keys are sorted, \(mismatches.count) mismatching, skipped \(skipped) (expected [])")
    }

    /// Removes only the legacy 5.x placeholder text messages ("Received an image" / "Received N images." /
    /// "Collected 1 attachments from tool ...") from canonical JSON message strings so the two refactored holder seed
    /// conversations verify exact parity of all real text, tool calls, tool results, and image bytes.
    static func strippingLegacyHolderPlaceholders(from elements: [String]) -> [String] {
        elements.filter { element in
            guard let data = element.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let content = object["content"] as? String
            else { return true }
            let role = object["role"] as? String
            if role == "assistant" || role == "user", LegacyConversationConverter.isGeneratedImagePlaceholder(content) { return false }
            if role == "user", content.hasPrefix("Collected "), content.contains("attachments from tool ") { return false }
            return true
        }
    }

    /// Why today's request builder would hit an `assertionFailure` on these rows, if it would.
    static func appWouldAssert(_ snapshot: LegacyConversationSnapshot) -> String? {
        func metadata(_ row: LegacyMessageRow) -> [String: Any]? {
            row.metadata.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        }
        func group(_ row: LegacyMessageRow) -> String? { (metadata(row)?["tool_call_group"] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        let active = snapshot.messages.filter { !$0.removed }
        // A group is replayed as a whole when it has a call the app can decode (`ToolRequest` needs id, name and args).
        let groupsWithCalls = Set(active.compactMap { row -> String? in
            guard row.role == "toolHint", let request = metadata(row)?["tool_request"] as? [String: Any],
                  request["id"] is String, request["name"] is String, request["args"] is String
            else { return nil }
            return group(row)
        })
        let replayed = { (row: LegacyMessageRow) in group(row).map(groupsWithCalls.contains) ?? false }
        if active.contains(where: { $0.role == "user" && $0.document.isEmpty && !replayed($0) }) { return "user row without text" }
        // Attachments of user rows are rendered either way: directly, or after the results when a group replays a holder.
        let activeUsers = Set(active.filter { $0.role == "user" }.map(\.objectId))
        let badImage = snapshot.attachments.contains { attachment in
            !attachment.removed && attachment.type == "image" && activeUsers.contains(attachment.messageId)
                && ImageAttachmentProcessor.sendablePayload(for: attachment.imageRepresentation) == nil
        }
        return badImage ? "image the app cannot encode" : nil
    }

    // MARK: Large

    @Test
    func `large library: migration time and the time to open a conversation with 1000+ messages`() throws {
        // Local only (a few hundred MB, made by fd6-seed): without it the test passes and says so.
        guard FDConv.fixtureDirectory("large") != nil else {
            FDConv.report("fdconv large: skipped, no large library in /tmp/fdconv-fixtures/large, .airbuild/fd6-fixtures/large or .fd6-fixtures/large")
            return
        }
        let copyStart = ContinuousClock.now
        let fixture = try #require(try Self.open("large"))
        defer {
            fixture.reader.close()
            try? FileManager.default.removeItem(at: fixture.directory)
        }
        try Self.measureLibrary(fixture.reader, label: "large", setup: "fixture copy \(Self.format(Self.seconds(copyStart))) s")
    }

    /// S1: a snapshot never comes back with rows or fields missing; a read it cannot do throws.
    @Test @MainActor
    func `snapshot: every row is read, and a read that fails throws instead of returning fewer rows`() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("fdconv-snapshot-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let seeder = try SQLiteTestSeeder(databaseDir: directory)
        let factory = LegacyScenarios.rich().factory
        let conversation = try seeder.conversationMake { $0.update(\.title, to: "Snapshot") }
        try ConversationRequestParityTests.insert(factory.snapshot, into: conversation.id, seeder: seeder)
        try seeder.checkpointAndClose()
        var reader = seeder.makeReader()
        let direct = try DirectCounts(reader)
        let snapshot = try #require(try reader.legacyConversationSnapshot(identifier: conversation.id))
        #expect(snapshot.messages.count == factory.messages.count && snapshot.attachments.count == factory.attachments.count)
        #expect(try snapshot.messages.count == direct.messages(conversation: conversation.id))
        #expect(try snapshot.attachments.count == direct.attachments(conversation: conversation.id))
        #expect(try reader.legacyConversationSnapshot(identifier: "no-such-conversation") == nil)

        // A status that does not decode: not dropped, not emptied (the search results would be lost), the read throws.
        let web = try #require(snapshot.messages.first { $0.role == "webSearch" }).objectId
        try direct.sqlite.exec("UPDATE Message SET webSearchStatus = X'7B6E6F74' WHERE objectId = '\(web)'")
        reader = LegacySQLiteReader(databaseDir: directory)
        #expect(throws: LegacySnapshotError.undecodableColumn(table: "Message", objectId: web, column: "webSearchStatus")) {
            try reader.legacyConversationSnapshot(identifier: conversation.id)
        }
        // An empty status column is the column's default, with a fixed id so every conversion
        // of the row writes the same bytes.
        try direct.sqlite.exec("UPDATE Message SET webSearchStatus = X'' WHERE objectId = '\(web)'")
        reader = LegacySQLiteReader(databaseDir: directory)
        let emptied = try #require(try reader.legacyConversationSnapshot(identifier: conversation.id))
        #expect(emptied.messages.count == factory.messages.count)
        let emptiedStatus = try #require(emptied.messages.first { $0.objectId == web }).webSearchStatus
        #expect(emptiedStatus.id.uuidString == "00000000-0000-0000-0000-000000000000" && emptiedStatus.searchResults.isEmpty)

        // Tables that cannot be read: the query error comes through, no empty list.
        try direct.sqlite.exec("DROP TABLE Attachment")
        reader = LegacySQLiteReader(databaseDir: directory)
        #expect(throws: (any Error).self) { try reader.legacyConversationSnapshot(identifier: conversation.id) }
        try direct.sqlite.exec("DROP TABLE CloudModel")
        reader = LegacySQLiteReader(databaseDir: directory)
        #expect(throws: (any Error).self) { try reader.legacyModelLookup() }
        try direct.sqlite.exec("DROP TABLE Message")
        reader = LegacySQLiteReader(databaseDir: directory)
        #expect(throws: (any Error).self) { try reader.legacyConversationSnapshot(identifier: conversation.id) }
        try direct.sqlite.exec("DROP TABLE Conversation")
        reader = LegacySQLiteReader(databaseDir: directory)
        #expect(throws: (any Error).self) { try reader.legacyConversationIdentifiers() }
        #expect(throws: (any Error).self) { try reader.legacyConversationSnapshot(identifier: conversation.id) }
    }

    /// The same timings on a library built here through `SQLiteTestSeeder`, so there are numbers without the fd6-seed
    /// fixture: one conversation of 1200+ rows and 150 short ones.
    @Test @MainActor
    func `synthetic library: migration time and the time to open a conversation with 1000+ messages`() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("fdconv-synthetic-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let seeder = try SQLiteTestSeeder(databaseDir: directory)
        let buildStart = ContinuousClock.now
        let base = Date(timeIntervalSince1970: 1_700_000_000.25)
        var library = [LegacyScenarios.long(turns: 450, conversationId: UUID().uuidString, base: base)]
        for index in 0 ..< 150 {
            library.append(LegacyScenarios.long(turns: 6, conversationId: UUID().uuidString, base: base.addingTimeInterval(Double(index + 1) * 86400)))
        }
        for factory in library {
            let conversation = try seeder.conversationMake { $0.update(\.title, to: factory.conversation.title) }
            try ConversationRequestParityTests.insert(factory.snapshot, into: conversation.id, seeder: seeder)
        }
        try seeder.checkpointAndClose()
        try Self.measureLibrary(seeder.makeReader(), label: "synthetic", setup: "building the library \(Self.format(Self.seconds(buildStart))) s")
    }

    /// Converts every conversation of the library and writes the packages (timed by step), then opens the biggest
    /// conversation five times (read + parse + tree + projection + display list) and merges it with itself. Checks on
    /// the way: the snapshots hold every row (direct COUNT(*)), no file has a tool result without its call or anything
    /// the pairing safety net drops, pi's last line is on the active branch, and on a sample merging gives back the
    /// single conversion (`checkMerges`).
    static func measureLibrary(_ reader: LegacySQLiteReader, label: String, setup: String, sourceLocation: SourceLocation = #_sourceLocation) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("fdconv-\(label)-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let start = ContinuousClock.now
        let lookup = try reader.legacyModelLookup()
        let ids = try reader.legacyConversationIdentifiers()
        var readSeconds = 0.0
        var convertSeconds = 0.0
        var writeSeconds = 0.0
        var messages = 0
        var attachments = 0
        var bytes = 0
        var largest: (count: Int, converted: ConvertedConversation, snapshot: LegacyConversationSnapshot)?
        var sample: [(converted: ConvertedConversation, snapshot: LegacyConversationSnapshot)] = []
        for (index, id) in ids.enumerated() {
            let readStart = ContinuousClock.now
            guard let snapshot = try reader.legacyConversationSnapshot(identifier: id) else { continue }
            readSeconds += seconds(readStart)
            let convertStart = ContinuousClock.now
            let converted = try LegacyConversationConverter.convert(snapshot, models: lookup)
            convertSeconds += seconds(convertStart)
            let writeStart = ContinuousClock.now
            try converted.write(toRoot: root)
            writeSeconds += seconds(writeStart)
            messages += snapshot.messages.count
            attachments += snapshot.attachments.count
            bytes += converted.jsonl.count + converted.attachments.values.reduce(0) { $0 + $1.count }
            if !converted.isDeleted, snapshot.messages.count > (largest?.count ?? 0) { largest = (snapshot.messages.count, converted, snapshot) }
            if !converted.isDeleted, index % 20 == 0 { sample.append((converted, snapshot)) }
        }
        let totalSeconds = seconds(start)

        // Outside the timing: rows read, and what every file holds.
        let direct = try DirectCounts(reader).totals()
        #expect(messages == direct.messages && attachments == direct.attachments, "snapshots \(messages)/\(attachments) rows, database \(direct.messages)/\(direct.attachments)", sourceLocation: sourceLocation)
        var orphanResults = 0
        var safetyNetDrops = 0
        var legacySteps = 0
        var offBranch: [String] = []
        for id in ids {
            guard let snapshot = try reader.legacyConversationSnapshot(identifier: id), !snapshot.conversation.removed else { continue }
            let converted = try LegacyConversationConverter.convert(snapshot, models: lookup)
            let tree = ConversationTree(data: converted.jsonl)
            orphanResults += FDConv.orphanToolResults(tree).count
            let projection = tree.projection()
            safetyNetDrops += projection.droppedToolCallIds.count + projection.droppedToolResultIds.count + projection.hollowAssistantIds.count
            legacySteps += tree.entries.filter { !$0.isErased && $0.customType == ConversationFileFormat.CustomType.legacyStep }.count
            if FDConv.piLastLinePath(tree) != FDConv.livePath(tree) { offBranch.append(snapshot.conversation.title) }
        }
        #expect(orphanResults == 0 && safetyNetDrops == 0, "tool results without a call \(orphanResults), safety-net drops \(safetyNetDrops)", sourceLocation: sourceLocation)
        #expect(offBranch.isEmpty, "pi's last line off the active branch: \(offBranch.prefix(5))", sourceLocation: sourceLocation)
        if let largest { sample.append((largest.converted, largest.snapshot)) }
        let mergeCheck = try checkMerges(sample, models: lookup, sourceLocation: sourceLocation)
        FDConv.report("fdconv \(label) checks: rows match COUNT(*) (\(direct.messages) messages, \(direct.attachments) attachments); \(legacySteps) legacy steps, 0 tool results without a call, 0 safety-net drops; \(mergeCheck)")
        FDConv.report("fdconv \(label) migration: \(ids.count) conversations, \(messages) message rows, \(attachments) attachment rows, \(format(Double(bytes) / 1_048_576)) MB written; total \(format(totalSeconds)) s (read \(format(readSeconds)) s, convert \(format(convertSeconds)) s, write \(format(writeSeconds)) s); \(setup)")

        let biggest = try #require(largest, sourceLocation: sourceLocation)
        #expect(biggest.count >= 1000, "the library has a conversation with 1000+ rows", sourceLocation: sourceLocation)
        let package = root.appendingPathComponent(biggest.converted.relativePath)
        let data = try ConversationPackage.read(package: package).jsonl
        // Per step: read, parse, tree, projection, display list, total.
        var steps: [[Double]] = Array(repeating: [], count: 6)
        var displayed = 0
        var projected = 0
        for _ in 0 ..< 5 {
            var marks = [ContinuousClock.now]
            let fileData = try Data(contentsOf: ConversationPackage.jsonlURL(package: package))
            marks.append(.now)
            let contents = ConversationFileContents.parse(fileData)
            marks.append(.now)
            let tree = ConversationTree(contents: contents)
            marks.append(.now)
            let projection = tree.projection()
            marks.append(.now)
            let display = tree.displayItems()
            marks.append(.now)
            for step in 0 ..< 5 { steps[step].append(seconds(marks[step + 1] - marks[step])) }
            steps[5].append(seconds(marks[5] - marks[0]))
            projected = projection.messages.count
            displayed = display.count
        }
        let mergeStart = ContinuousClock.now
        let merged = try ConversationMerge.merge([data, data]).data
        let mergeSeconds = seconds(mergeStart)
        #expect(merged == data, sourceLocation: sourceLocation)
        let medians = steps.map { $0.sorted()[$0.count / 2] * 1000 }
        let breakdown = zip(["read", "parse", "tree", "projection", "display"], medians).map { "\($0) \(format($1))" }.joined(separator: ", ")
        FDConv.report("fdconv \(label) open: \(biggest.count) rows, \(data.count / 1024) KB jsonl, \(projected) projected messages, \(displayed) display items; open median \(format(medians[5])) ms (\(breakdown) ms), max \(format((steps[5].max() ?? 0) * 1000)) ms; merge with itself \(format(mergeSeconds * 1000)) ms")
        try FDConv.export("\(label)-biggest", jsonl: data, attachments: biggest.converted.attachments, conversationId: biggest.converted.conversationId, creationMilliseconds: biggest.converted.creationMilliseconds)
    }

    /// N2: merging is checked beyond idempotence on real-shaped files. For each sampled conversation:
    /// - converting its rows in reverse order gives the same bytes, and merging that with the first conversion does too;
    /// - its lines shuffled merge back to the file;
    /// - its lines split between two devices (an overlap, each side shuffled) merge back to the file, in both orders.
    static func checkMerges(_ sample: [(converted: ConvertedConversation, snapshot: LegacyConversationSnapshot)], models: @escaping LegacyConversationConverter.ModelLookup, sourceLocation: SourceLocation) throws -> String {
        let start = ContinuousClock.now
        var generator = SeededGenerator(seed: 0x0F06)
        var lines = 0
        for (converted, snapshot) in sample {
            let file = converted.jsonl
            let title = snapshot.conversation.title
            let reversed = LegacyConversationSnapshot(conversation: snapshot.conversation, messages: snapshot.messages.reversed(), attachments: snapshot.attachments.reversed())
            let again = try LegacyConversationConverter.convert(reversed, models: models)
            #expect(again.jsonl == file && again.attachments == converted.attachments, "\(title): rows in another order", sourceLocation: sourceLocation)
            #expect(try ConversationMerge.merge([again.jsonl, file]).data == file, "\(title): two conversions merged", sourceLocation: sourceLocation)

            let contents = ConversationFileContents.parse(file)
            lines += contents.lines.count
            func device(_ selected: [ConversationLine]) -> Data {
                ConversationFileContents(header: contents.header, lines: selected.shuffled(using: &generator)).serialized()
            }
            #expect(try ConversationMerge.merge([device(contents.lines)]).data == file, "\(title): shuffled lines", sourceLocation: sourceLocation)
            var first: [ConversationLine] = []
            var second: [ConversationLine] = []
            for line in contents.lines {
                switch generator.next() % 3 {
                case 0: first.append(line)
                case 1: second.append(line)
                default:
                    first.append(line)
                    second.append(line)
                }
            }
            let a = device(first)
            let b = device(second)
            #expect(try ConversationMerge.merge([a, b]).data == file, "\(title): two devices", sourceLocation: sourceLocation)
            #expect(try ConversationMerge.merge([b, a]).data == file, "\(title): two devices, other order", sourceLocation: sourceLocation)
        }
        return "merge checks on \(sample.count) conversations (\(lines) lines) in \(format(seconds(start))) s"
    }
}
