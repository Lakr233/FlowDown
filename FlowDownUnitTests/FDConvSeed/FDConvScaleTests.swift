import CryptoKit
@preconcurrency @testable import FlowDown
import Foundation
@testable import Storage
import class Storage.Attachment
import Testing
import UIKit

extension FDConvSeedTests {
    /// About 3000 conversations over two years, written in batches with Storage, for converter performance runs.
    @Test(.enabled(if: FDSeedEnvironment.isEnabled))
    func `large database for converter performance`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        let manifest = try FDSeedLargeGenerator().run()
        let database = try #require(manifest["database"] as? [String: Any])
        #expect(database["integrity"] as? String == "ok")
        #expect((database["bytes"] as? Int ?? .max) < 300 * 1024 * 1024)
        let total = (manifest["conversations"] as? [String: Any])?["total"] as? Int ?? 0
        #expect(total >= 3000)
    }
}

/// Writes the large database. Rows take the shape the app wrote at their date, so older conversations carry older shapes.
struct FDSeedLargeGenerator {
    var seed: UInt64 = 0xF06D_5EED_2026
    var conversationCount = 3000
    var hugeConversationCount = 4
    var distinctImageCount = 300
    var batchSize = 4000
    let now = FDSeedClock.now

    private static let day: TimeInterval = 86400
    private static func date(_ text: String) -> Date { ISO8601DateFormatter().date(from: text) ?? .distantPast }
    /// When each shape appeared (the commit that started writing it) or went away.
    private static let modelIDSince = date("2025-11-13T00:00:00Z") // 9dd433b0: model_id and tool_request metadata
    private static let webSearchToolSince = date("2026-08-08T00:00:00Z") // 53568d2f: web search became a tool
    private static let webSearchRemoved = date("2026-11-24T00:00:00Z") // 664835bf (#394), and d5ec7f32 (#397) for error rows
    private static let holderSince = date("2026-10-13T00:00:00Z") // 024c48d0: attachment_holder rows for tool images
    private static let timestampSince = date("2026-12-10T00:00:00Z") // bf4f5bca (#469): prompt_timestamp
    private static let groupsSince = date("2026-12-14T12:00:00Z") // 190eb6dd (#497): tool_call_group, model_output, cache hints

    private struct Batch {
        var conversations: [Conversation] = []
        var messages: [Message] = []
        var attachments: [Attachment] = []
        var count: Int { conversations.count + messages.count + attachments.count }

        mutating func take() -> Batch {
            defer { self = Batch() }
            return self
        }
    }

    private struct Corpus {
        var blocks: [String] = []
        var answers: [String] = []
        var reasoning: [String] = []
        var prompts: [String] = []
    }

    func run() throws -> [String: Any] {
        let started = Date()
        var timings: [String: Double] = [:]
        var rng = FDSeedRandom(seed: seed)
        let directory = try FDSeedEnvironment.makeWorkDirectory("large")
        let corpus = Self.corpus()

        var mark = Date()
        let media = Self.media(count: distinctImageCount)
        let audio = (try? Data(contentsOf: FDSeedEnvironment.sampleAudioURL)) ?? Data()
        // 128 pt as auto-rename writes them (ConversationSession+Metadata), 64 pt as templates and compressed copies do.
        let icons = ["\u{1F4DA}", "\u{1F9E0}", "\u{1F4AC}", "\u{1F680}", "\u{1F33F}", "\u{1F3B5}", "\u{1F4CA}", "\u{1F6E0}\u{FE0F}", "\u{1F98A}", "\u{2615}\u{FE0F}", "\u{1F30D}", "\u{1F4DD}"].map { FDSeedRowFactory.icon($0) }
        let smallIcons = ["\u{1F5DC}\u{FE0F}", "\u{1F636}", "\u{1F1EB}\u{1F1F7}", "\u{1F4BC}"].map { FDSeedRowFactory.icon($0, size: 64) }
        timings["media"] = Date().timeIntervalSince(mark)

        let devices = [Storage.deviceId, "8C1D6A52-5F57-4B5E-9E0B-2D3A4C5B6E7F", "F0E1D2C3-B4A5-4697-8899-AABBCCDDEEFF"]
        let modelIDs = ["5B0C2F4E-1D3A-4C5B-8E7F-001122334455", "A1B2C3D4-E5F6-4789-9ABC-DEF012345678", "0F1E2D3C-4B5A-4968-8776-655443322110", "77777777-8888-4999-AAAA-BBBBCCCCDDDD"]
        let start = now.addingTimeInterval(-730 * Self.day)

        mark = Date()
        let storage = try FDSeedStandardOutput.silenced { try Storage.makeForTesting(name: "FDSeedLarge", databaseDir: directory) }
        var pending = Batch()
        var late = Batch()
        var stats = Stats()
        var imageCursor = 0
        let huge = Set((0 ..< hugeConversationCount).map { 37 + $0 * 701 })

        func flush() throws {
            guard pending.count > 0 else { return }
            let batch = pending.take()
            try FDSeedStandardOutput.silenced {
                try FDSeedRowFactory.insert(into: storage, conversations: batch.conversations, messages: batch.messages, attachments: batch.attachments)
            }
        }

        for index in 0 ..< conversationCount {
            let factory = FDSeedRowFactory(deviceId: devices[rng.int(in: 0 ... 9) < 7 ? 0 : rng.int(in: 1 ... 2)])
            let rowTarget: Int = if huge.contains(index) {
                rng.int(in: 1000 ... 1600)
            } else if rng.chance(0.8) {
                rng.int(in: 5 ... 30)
            } else {
                rng.int(in: 31 ... 60)
            }
            // A turn adds at most about 2000 seconds over at least two rows, so the conversation ends before now.
            // A few percent start in the last day and a half, where the newest shapes appear.
            let picked = rng.chance(0.03) ? now.addingTimeInterval(-rng.unit() * 1.5 * Self.day) : start.addingTimeInterval(rng.unit() * 730 * Self.day)
            let created = min(picked, now.addingTimeInterval(-120 - TimeInterval(rowTarget) * 1000))
            let modelID = rng.pick(modelIDs)
            let removedConversation = rng.chance(0.02)
            var removalDate = now.addingTimeInterval(-rng.unit() * 25 * Self.day)

            var rows: [(message: Message, attachments: [Attachment])] = []
            var t = created
            func tick(_ range: ClosedRange<Int>) -> Date {
                t = min(now.addingTimeInterval(-60), t.addingTimeInterval(TimeInterval(rng.int(in: range))))
                return t
            }
            func meta(_ values: [String: Any]) -> [String: Any]? { values.isEmpty ? nil : values }

            if rng.chance(0.92) {
                rows.append((factory.message("", .system, at: tick(0 ... 1), document: "You are an assistant in FlowDown. Respond in the user\u{2019}s language."), []))
            }
            var turn = 0
            while rows.count < rowTarget {
                turn += 1
                let userDate = tick(20 ... 1800)
                var userMeta: [String: Any] = [:]
                if userDate >= Self.timestampSince { userMeta["prompt_timestamp"] = Self.promptTimestamp(userDate) }
                let user = factory.message("", .user, at: userDate, document: rng.pick(corpus.prompts), metadata: meta(userMeta))
                var userAttachments: [Attachment] = []
                if rng.chance(0.06) {
                    let image = imageCursor < media.count ? media[imageCursor] : rng.pick(media)
                    imageCursor += 1
                    userAttachments.append(factory.attachment(user.id, type: "image", name: "Image", at: userDate, image: image.data, preview: image.preview, suffix: "\(UUID().uuidString).\(image.ext)"))
                }
                if rng.chance(0.012) {
                    userAttachments.append(factory.attachment(user.id, type: "audio", name: "Recording \(turn).m4a", at: userDate, image: audio, text: "Duration: 0:01\nSize: 2 KB", suffix: "\(UUID().uuidString).m4a"))
                }
                if rng.chance(0.02) {
                    let body = (0 ..< rng.int(in: 2 ... 30)).map { _ in rng.pick(corpus.blocks) }.joined(separator: "\n\n")
                    let name = rng.chance(0.5) ? "notes-\(index)-\(turn).txt" : rng.chance(0.5) ? "report-\(index).pdf" : "Pasteboard-\(UUID().uuidString).txt"
                    userAttachments.append(factory.attachment(user.id, type: "text", name: name, at: userDate, text: body, suffix: name))
                }
                rows.append((user, userAttachments))

                if userDate < Self.webSearchToolSince, rng.chance(0.04) {
                    var status = Message.WebSearchStatus()
                    status.queries = [String(user.document.prefix(40))]
                    status.numberOfSource = 1
                    status.proccessProgress = rng.chance(0.85) ? 0 : -1
                    rows.append((factory.message("", .webSearch, at: tick(1 ... 4), search: status), []))
                }

                let toolTurn = rng.chance(0.08)
                let assistantDate = tick(2 ... 90)
                var assistantMeta: [String: Any] = [:]
                if assistantDate >= Self.modelIDSince { assistantMeta["model_id"] = modelID }
                let reasoningText = rng.chance(0.28) ? rng.pick(corpus.reasoning) : ""
                let thinking = reasoningText.isEmpty ? 0 : Double(rng.int(in: 1 ... 40))
                let failed = rng.chance(0.015)
                let document: String = if failed {
                    (assistantDate < Self.webSearchRemoved ? "```\n" : "```error\n") + rng.pick(["The request timed out.", "Internal server error", "Rate limit reached for requests"])
                } else if toolTurn {
                    "Let me check that with a tool."
                } else {
                    Self.answer(corpus, &rng)
                }
                if toolTurn, assistantDate >= Self.groupsSince { assistantMeta["tool_call_group"] = UUID().uuidString }
                rows.append((factory.message("", .assistant, at: assistantDate, document: document, reasoning: reasoningText, thinking: thinking, metadata: meta(assistantMeta)), []))

                if toolTurn {
                    let group = assistantMeta["tool_call_group"] as? String
                    let calls = group == nil ? 1 : rng.int(in: 1 ... 3)
                    for call in 0 ..< calls {
                        let date = tick(1 ... 8)
                        let url = "https://example.com/article/\(rng.int(in: 1 ... 9999))"
                        var toolMeta: [String: Any] = [:]
                        if date >= Self.modelIDSince { toolMeta["tool_request"] = FDSeedRowFactory.toolRequest(id: FDSeedRowFactory.callID(), name: "scrape_web_page", args: ["url": url]) }
                        if let group {
                            toolMeta["tool_call_group"] = group
                            toolMeta["tool_call_index"] = call
                        }
                        let ok = rng.chance(0.85)
                        let message = ok ? "Title: Article\n\n" + rng.pick(corpus.blocks) : "Failed to fetch the page: HTTP 404"
                        if !ok, group != nil { toolMeta["model_output"] = "Tool execution failed. Reason: Failed to fetch the page: HTTP 404" }
                        rows.append((factory.message("", .toolHint, at: date, metadata: meta(toolMeta), tool: .init(name: "Web Scraper", state: ok ? 1 : 2, message: message)), []))
                    }
                    if date(of: rows) >= Self.holderSince, rng.chance(0.2) {
                        let date = tick(1 ... 3)
                        var holderMeta: [String: Any] = ["attachment_holder": true]
                        if let group { holderMeta["tool_call_group"] = group }
                        let holder = factory.message("", .user, at: date, document: "Collected 1 attachments from tool Advanced Features.", metadata: holderMeta)
                        let image = rng.pick(media)
                        rows.append((holder, [factory.attachment(holder.id, type: "image", name: "Tool Provided Image", at: date, image: image.data, preview: image.preview)]))
                    }
                    var followMeta: [String: Any] = [:]
                    let followDate = tick(3 ... 60)
                    if followDate >= Self.modelIDSince { followMeta["model_id"] = modelID }
                    rows.append((factory.message("", .assistant, at: followDate, document: Self.answer(corpus, &rng), metadata: meta(followMeta)), []))
                }
                if rng.chance(0.01) { rows.append((factory.message("", .hint, at: tick(1 ... 2), document: "User cancelled the operation."), [])) }
                if t >= Self.groupsSince, rng.chance(0.05) {
                    rows.append((factory.message("", .hint, at: tick(0 ... 1), document: "Inference cache reset: the model changed."), []))
                }
            }

            let lastDate = t
            if removalDate < lastDate { removalDate = min(now.addingTimeInterval(-30), lastDate.addingTimeInterval(3600)) }
            let isLate = now.timeIntervalSince(removalDate) < 10 * Self.day
            let title = Self.title(for: rows.first { $0.message.role == .user }?.message.document ?? "Conversation \(index)")
            let icon: Data = if rng.chance(0.12) {
                rng.pick(icons)
            } else if rng.chance(0.08) {
                rng.pick(smallIcons)
            } else {
                Data()
            }
            stats.iconBytes += icon.count
            if !icon.isEmpty { stats.icons += 1 }
            let conversation = factory.conversation(
                title: title, creation: created, icon: icon, modelId: rng.chance(0.85) ? modelID : nil,
                favorite: rng.chance(0.03), autoRename: rng.chance(0.04), removedAt: removedConversation ? removalDate : nil,
            )

            // Single deletions and deletions with what follows, in conversations that stay.
            var removedFrom: Int?
            var removedSingle: Int?
            if !removedConversation, rows.count > 6, rng.chance(0.1) {
                let candidates = rows.indices.filter { rows[$0].message.role == .user && $0 > 2 }
                if let pick = candidates.isEmpty ? nil : rng.pick(candidates) {
                    if rng.chance(0.5) { removedFrom = pick } else if pick + 1 < rows.count, rows[pick + 1].message.role == .assistant { removedSingle = pick + 1 }
                }
            }
            let messageRemoval = removedConversation ? removalDate : min(now.addingTimeInterval(-30), max(lastDate, removalDate))
            let messageIsLate = now.timeIntervalSince(messageRemoval) < 10 * Self.day

            if removedConversation {
                stats.removedConversations += 1
                if isLate { late.conversations.append(conversation) } else { pending.conversations.append(conversation) }
            } else {
                pending.conversations.append(conversation)
            }
            stats.rowsPerConversation.append(rows.count)
            if huge.contains(index) { stats.huge.append([conversation.id: rows.count]) }
            stats.first = min(stats.first, created)
            stats.last = max(stats.last, lastDate)

            for (offset, row) in rows.enumerated() {
                row.message.update(\.conversationId, to: conversation.id)
                row.message.markModified(row.message.creation)
                let removed = removedConversation || (removedFrom.map { offset >= $0 } ?? false) || removedSingle == offset
                let when = removedConversation ? removalDate : messageRemoval
                if removed {
                    row.message.update(\.removed, to: true)
                    row.message.markModified(when)
                    for attachment in row.attachments {
                        attachment.update(\.removed, to: true)
                        attachment.markModified(when)
                    }
                    stats.removedMessages += 1
                }
                let goesLate = removed && (removedConversation ? isLate : messageIsLate)
                if goesLate {
                    late.messages.append(row.message)
                    late.attachments.append(contentsOf: row.attachments)
                } else {
                    pending.messages.append(row.message)
                    pending.attachments.append(contentsOf: row.attachments)
                }
                stats.count(row.message.role.rawValue, removed: removed)
                for attachment in row.attachments { stats.count(attachment: attachment.type, removed: removed) }
            }
            if pending.count >= batchSize { try flush() }
        }
        try flush()
        timings["insert"] = Date().timeIntervalSince(mark)

        // The launch clean-up empties rows removed before the last launch; rows removed since keep their content.
        mark = Date()
        let cutoff = now.addingTimeInterval(-Storage.DeleteAfterDuration)
        try FDSeedStandardOutput.silenced {
            try storage.runTransaction { _ = try storage.clearRemovedContent(modifiedAfter: cutoff, handle: $0) }
            try FDSeedRowFactory.insert(into: storage, conversations: late.conversations, messages: late.messages, attachments: late.attachments)
        }
        stats.lateRemovedRows = late.count
        storage.closeForTesting()
        timings["clean_up_and_late_removals"] = Date().timeIntervalSince(mark)

        mark = Date()
        let staging = directory.appendingPathComponent("export", isDirectory: true)
        let file = try FDSeedDatabaseFiles.copySingleFile(from: directory, to: staging)
        let db = try FDSQLite(path: file.path)
        let tables = try db.tables()
        for table in ["CloudModel", "ModelContextServer", "UploadQueue"] where tables.contains(table) { try db.exec("DELETE FROM \(table)") }
        try db.exec("VACUUM")
        let integrity = try db.scalar("PRAGMA integrity_check").string
        var tableCounts: [String: Int] = [:]
        for table in try db.tables() { tableCounts[table] = try db.scalar("SELECT COUNT(*) FROM \(table)").int }
        var hashes: Set<Data> = []
        for row in try db.query("SELECT imageRepresentation FROM Attachment WHERE type = 'image' AND length(imageRepresentation) > 0") {
            hashes.insert(Data(SHA256.hash(data: row[0].data)))
        }
        let cleared = try db.scalar("SELECT COUNT(*) FROM Message WHERE removed = 1 AND document = '' AND metadata IS NULL").int
        let userVersion = try db.scalar("PRAGMA user_version").int
        timings["export"] = Date().timeIntervalSince(mark)

        let out = FDSeedEnvironment.outputDirectory.appendingPathComponent("large", isDirectory: true)
        try FDSeedDatabaseFiles.replaceDirectory(out)
        let target = out.appendingPathComponent("database.db")
        try FileManager.default.copyItem(at: file, to: target)
        try? FileManager.default.removeItem(at: directory)
        timings["total"] = Date().timeIntervalSince(started)

        let sizes = stats.rowsPerConversation
        let manifest: [String: Any] = [
            "kind": "fd6-seed-large",
            "generated_at": ISO8601DateFormatter().string(from: Date()),
            "generator": ["test": "FlowDownUnitTests/FDConvSeed/FDConvScaleTests.swift", "seed": String(seed, radix: 16), "writer": "Storage.putSyncable in batches of \(batchSize) rows"],
            "database": [
                "file": "database.db", "bytes": FDSeedDatabaseFiles.size(of: target), "integrity": integrity,
                "user_version": userVersion, "tables": tableCounts,
            ],
            "conversations": [
                "total": conversationCount, "removed": stats.removedConversations,
                "rows_per_conversation": [
                    "min": sizes.min() ?? 0, "max": sizes.max() ?? 0, "mean": sizes.isEmpty ? 0 : sizes.reduce(0, +) / sizes.count,
                    "5-30": sizes.count { (5 ... 30).contains($0) }, "31-60": sizes.count { (31 ... 60).contains($0) },
                    "61-999": sizes.count { (61 ... 999).contains($0) }, "1000+": sizes.count { $0 >= 1000 },
                ],
                "huge": stats.huge,
                "first_created_at": ISO8601DateFormatter().string(from: stats.first),
                "last_message_at": ISO8601DateFormatter().string(from: stats.last),
            ],
            "messages": stats.messages,
            "attachments": stats.attachments,
            "distinct_images": hashes.count,
            "conversation_icons": ["count": stats.icons, "bytes": stats.iconBytes, "note": "emoji PNGs from String.textToImage, 128 pt and 64 pt as the app writes them"],
            "removed": [
                "messages": stats.removedMessages, "messages_content_cleared": cleared,
                "rows_removed_after_last_launch": stats.lateRemovedRows,
                "note": "Rows removed 10 to 25 days ago were emptied by clearRemovedContent, as the launch clean-up does; rows removed in the last 10 days keep their content.",
            ],
            "devices": devices.count,
            "timings_seconds": timings.mapValues { ($0 * 100).rounded() / 100 },
            "shapes_by_date": [
                "before 2025-11-13 (9dd433b0)": "no model_id or tool_request metadata; tool rows carry ToolStatus only",
                "before 2026-08-08 (53568d2f)": "web search pre-action rows (role webSearch, no tool_request)",
                "before 2026-11-24 (d5ec7f32)": "error rows start with ```\\n instead of ```error\\n",
                "from 2026-10-13 (024c48d0)": "tool image holder rows with attachment_holder",
                "from 2026-12-10 (bf4f5bca)": "prompt_timestamp on user rows",
                "from 2026-12-14 (190eb6dd)": "tool_call_group, tool_call_index, model_output; cache reset hints",
            ],
        ]
        try FDSeedDatabaseFiles.writeJSON(manifest, to: out.appendingPathComponent("manifest.json"))
        return manifest
    }

    private func date(of rows: [(message: Message, attachments: [Attachment])]) -> Date { rows.last?.message.creation ?? .distantPast }

    // MARK: Content

    private struct Stats {
        var messages: [String: [String: Int]] = [:]
        var attachments: [String: [String: Int]] = [:]
        var removedConversations = 0
        var removedMessages = 0
        var lateRemovedRows = 0
        var icons = 0
        var iconBytes = 0
        var rowsPerConversation: [Int] = []
        var huge: [[String: Int]] = []
        var first = Date.distantFuture
        var last = Date.distantPast

        mutating func count(_ role: String, removed: Bool) { messages[role, default: [:]][removed ? "removed" : "active", default: 0] += 1 }
        mutating func count(attachment type: String, removed: Bool) { attachments[type, default: [:]][removed ? "removed" : "active", default: 0] += 1 }
    }

    private struct Picture {
        let data: Data
        let preview: Data
        let ext: String
    }

    private static func media(count: Int) -> [Picture] {
        var rng = FDSeedRandom(seed: 0x1A6E)
        return (0 ..< count).map { index in
            let png = index % 6 == 5
            let data = png
                ? FDSeedMedia.alphaPNG(seed: 1000 + index, side: rng.int(in: 128 ... 256), label: "#\(index)")
                : FDSeedMedia.photoJPEG(seed: 1000 + index, width: rng.int(in: 240 ... 640), height: rng.int(in: 180 ... 480), label: "#\(index)")
            return Picture(data: data, preview: ImageAttachmentProcessor.previewData(for: data) ?? data, ext: png ? "png" : "jpeg")
        }
    }

    /// Markdown blocks of the recorded replies; a fenced code block stays in one piece.
    private static func blocks(_ text: String) -> [String] {
        var result: [String] = []
        var current: [String] = []
        var fenced = false
        for line in text.components(separatedBy: "\n") {
            if line.hasPrefix("```") { fenced.toggle() }
            if line.trimmingCharacters(in: .whitespaces).isEmpty, !fenced {
                if !current.isEmpty { result.append(current.joined(separator: "\n")) }
                current = []
            } else {
                current.append(line)
            }
        }
        if !current.isEmpty { result.append(current.joined(separator: "\n")) }
        return result.filter { $0.count >= 12 && $0.components(separatedBy: "```").count % 2 == 1 }
    }

    private static func corpus() -> Corpus {
        var corpus = Corpus()
        for recording in FDSeedEnvironment.recordings().values {
            corpus.blocks += blocks(recording.content)
            if !recording.content.isEmpty { corpus.answers.append(recording.content) }
            if !recording.reasoning.isEmpty {
                corpus.reasoning.append(recording.reasoning)
                corpus.reasoning += recording.reasoning.components(separatedBy: "\n\n").filter { $0.count > 40 }
            }
            if !recording.prompt.isEmpty { corpus.prompts.append(recording.prompt) }
        }
        corpus.prompts += [
            "Can you help me plan a three-day trip to Kyoto in spring?", "What is the difference between a process and a thread?",
            "Rewrite this paragraph so it sounds friendlier.", "Explain the CAP theorem with an everyday example.",
            "Give me five dinner ideas with tofu.", "How do I undo the last git commit but keep the changes?",
            "Summarise the plot of Hamlet in three sentences.", "Why does my sourdough not rise?",
            "Translate \"see you tomorrow\" into French, Spanish and Japanese.", "Write a haiku about autumn rain.",
            "What are good habits for code review?", "How does HTTPS keep my password safe?",
            "Draft a polite email asking for a deadline extension.", "Compare SQLite and PostgreSQL for a small app.",
            "What should I check before buying a used bike?", "Explain recursion to a ten-year-old.",
            "List the steps to make cold brew coffee.", "How much water should I drink per day?",
            "Help me name a cat that is very lazy.", "What is a vector database?",
        ]
        if corpus.blocks.isEmpty { corpus.blocks = ["A short answer."] }
        if corpus.answers.isEmpty { corpus.answers = corpus.blocks }
        if corpus.reasoning.isEmpty { corpus.reasoning = ["Thinking about the question."] }
        return corpus
    }

    private static func answer(_ corpus: Corpus, _ rng: inout FDSeedRandom) -> String {
        if rng.chance(0.25) { return rng.pick(corpus.answers) }
        let count = rng.int(in: 1 ... 5)
        var parts = (0 ..< count).map { _ in rng.pick(corpus.blocks) }
        if rng.chance(0.3) { parts.insert("## " + rng.pick(["Overview", "Details", "Steps", "Summary", "Notes"]), at: 0) }
        return parts.joined(separator: "\n\n")
    }

    private static func title(for prompt: String) -> String {
        let line = prompt.components(separatedBy: .newlines).first ?? prompt
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.count > 36 ? String(trimmed.prefix(36)) + "\u{2026}" : trimmed
    }

    /// As ConversationSession records it for a user in Shanghai.
    private static func promptTimestamp(_ date: Date) -> String { date.promptDateTime(in: TimeZone(identifier: "Asia/Shanghai") ?? .current) }
}
