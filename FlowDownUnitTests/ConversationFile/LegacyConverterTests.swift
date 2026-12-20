import Foundation
@testable import Storage
import Testing

/// The legacy converter (mapping v2 sections 2–5 and 7-2) and the review's converter tests: determinism, devices with
/// inconsistent legacy data, Ato 5186's deletion cases, and every role, metadata key and attachment type.
@Suite
struct LegacyConverterTests {
    typealias JSON = ConversationJSON

    static func convert(_ factory: LegacyFactory) throws -> ConvertedConversation {
        try LegacyConversationConverter.convert(factory.snapshot, models: FDConv.models)
    }

    static func line(_ data: Data, _ id: String, sourceLocation: SourceLocation = #_sourceLocation) throws -> JSON {
        try #require(FDConv.entry(data, id: id.lowercased()), "no line \(id)", sourceLocation: sourceLocation)
    }

    static func blocks(_ line: JSON) -> [JSON] { line["message"]?["content"]?.arrayValue ?? [] }
    static func blocks(_ line: JSON, type: String) -> [JSON] { blocks(line).filter { $0["type"]?.stringValue == type } }
    static func isErased(_ line: JSON) -> Bool { line["fd"]?["erased"]?.boolValue == true }
    static func ms(_ date: Date) -> Int64 { ConversationTimestamp.milliseconds(of: date) }

    static func withoutPts(_ line: JSON) -> JSON {
        guard case var .object(fields) = line, case var .object(fd) = fields["fd"] ?? .null else { return line }
        fd["pts"] = nil
        fields["fd"] = .object(fd)
        return .object(fields)
    }

    static func row(_ factory: LegacyFactory, _ id: String) -> LegacyMessageRow {
        factory.messages.first { $0.objectId == id }!
    }

    /// Ids of the toolCall blocks on the projection, and of the tool results: they must match one to one.
    static func expectPaired(_ messages: [JSON], sourceLocation: SourceLocation = #_sourceLocation) {
        var calls: [String] = []
        var results: [String] = []
        for message in messages {
            switch message["role"]?.stringValue {
            case "assistant":
                calls += (message["content"]?.arrayValue ?? []).filter { $0["type"]?.stringValue == "toolCall" }.compactMap { $0["id"]?.stringValue }
            case "toolResult":
                results += [message["toolCallId"]?.stringValue ?? ""]
            default:
                break
            }
        }
        #expect(calls.sorted() == results.sorted(), "calls \(calls) results \(results)", sourceLocation: sourceLocation)
    }

    // MARK: 1. Determinism

    @Test
    func `the same rows converted twice, or read in another order, give identical bytes and attachments`() throws {
        let (factory, _) = LegacyScenarios.rich()
        let first = try Self.convert(factory)
        let second = try Self.convert(factory)
        #expect(first.jsonl == second.jsonl)
        #expect(first.attachments == second.attachments)
        var generator = SeededGenerator(seed: 0x5186)
        for _ in 0 ..< 8 {
            let shuffled = LegacyConversationSnapshot(
                conversation: factory.conversation,
                messages: factory.messages.shuffled(using: &generator),
                attachments: factory.attachments.shuffled(using: &generator),
            )
            let again = try LegacyConversationConverter.convert(shuffled, models: FDConv.models)
            #expect(again.jsonl == first.jsonl)
            #expect(again.attachments == first.attachments)
        }
        // The converter writes merge form: normalizing changes nothing.
        #expect(try ConversationMerge.normalize(first.jsonl) == first.jsonl)
        #expect(first.relativePath == "2025-12/2025-12-15/08-04-27-6f2b9c1a.fdconv")
        #expect(!first.isDeleted)

        let root = FDConv.outputDirectory("packages-twice")
        try? FileManager.default.removeItem(at: root)
        try first.write(toRoot: root.appendingPathComponent("first"))
        try second.write(toRoot: root.appendingPathComponent("second"))
        let a = try ConversationPackage.read(package: root.appendingPathComponent("first").appendingPathComponent(first.relativePath))
        let b = try ConversationPackage.read(package: root.appendingPathComponent("second").appendingPathComponent(second.relativePath))
        #expect(a.jsonl == b.jsonl && a.attachments == b.attachments && a.attachments == first.attachments)
        // Both copies get a projection dump too: the pi check fails on a package without one.
        for (name, converted) in [("first", first), ("second", second)] {
            try FDConv.writeProjectionDump(ConversationTree(data: converted.jsonl), packageURL: root.appendingPathComponent(name).appendingPathComponent(converted.relativePath))
        }
        try FDConv.export("rich", first)
        for (name, scenario) in [("tool-group", LegacyScenarios.toolGroup().factory), ("versions", LegacyScenarios.versions().factory), ("attachments", LegacyScenarios.attachments().factory)] {
            try FDConv.export(name, Self.convert(scenario))
        }
    }

    // MARK: 4. Every Role, Metadata Key And Attachment Type

    @Test
    func `every role, metadata key and attachment type converts and reads back to the same counts, texts and bytes`() throws {
        let (factory, ids) = LegacyScenarios.rich()
        let converted = try Self.convert(factory)
        let data = converted.jsonl
        let contents = ConversationFileContents.parse(data)
        #expect(contents.skippedLineNumbers.isEmpty)
        let tree = ConversationTree(contents: contents)
        #expect(tree.entries.count == contents.lines.count, "every line decodes as an entry")

        // Header (section 2).
        let header = try #require(contents.header?.json)
        #expect(header == .object([
            "type": .string("session"), "version": .int(3), "id": .string(factory.conversationId.lowercased()),
            "timestamp": .string("2025-12-15T08:04:27.123Z"), "cwd": .string(""),
        ]))

        // One record per non-holder row, removed rows erased in place (sections 3 and 5).
        // The active grouped tool attachment holder (`ids["holder"]`) folds directly into its toolResult (`ids["search"]`).
        let foldedHolderId = ids["holder"]!
        #expect(FDConv.entry(data, id: foldedHolderId.lowercased()) == nil, "grouped tool holder folded into toolResult")
        for row in factory.messages where row.objectId != foldedHolderId {
            let line = try Self.line(data, row.objectId)
            #expect(Self.isErased(line) == row.removed, "\(row.role) \(row.objectId)")
            #expect(line["timestamp"]?.stringValue == ConversationTimestamp.string(row.creation))
            #expect(line["fd"]?["rev"]?.int64Value ?? 0 >= Self.ms(row.modified))
        }

        // The chain: every record (versions aside) is the child of the one before it, with fd.pts = parent time, except
        // the tool row under the erased GROUP-2 reply: that reply owns its group by position only (metadata cleared), a
        // guess, so the row hung on it has no fd.pts (the reply keeps its own).
        let chain = contents.lines.filter { $0.versionOf == nil }
        #expect(chain.first?.parentId == nil)
        for (parent, child) in zip(chain, chain.dropFirst()) {
            #expect(child.parentId == parent.id, "\(child.id ?? "") after \(parent.id ?? "")")
            #expect(child.pts == (child.id == ids["orphanCall"]!.lowercased() ? nil : parent.timestampMilliseconds), "\(child.id ?? "")")
            #expect((child.timestampMilliseconds ?? 0) >= (parent.timestampMilliseconds ?? 0))
        }

        // system
        let system = try Self.line(data, ids["system"]!)
        #expect(system["message"] == .object(["role": .string("system"), "content": .string("You are FlowDown."), "timestamp": .int(Self.ms(Self.row(factory, ids["system"]!).creation))]))

        // user + the three attachment types (section 4).
        let question = try Self.line(data, ids["question"]!)
        let questionBlocks = Self.blocks(question)
        #expect(questionBlocks.count == 4)
        #expect(question["message"]?["fd"]?["promptTimestamp"]?.stringValue == LegacyScenarios.promptTimestamp)
        let jpegName = ConversationAttachmentFile.sha256Hex(LegacyFactory.jpeg) + ".jpg"
        let previewName = ConversationAttachmentFile.sha256Hex(LegacyFactory.previewJPEG) + ".jpg"
        #expect(questionBlocks[0] == .object([
            "type": .string("image"), "data": .string(""), "mimeType": .string("image/jpeg"),
            "fd": .object([
                "file": .string(jpegName), "preview": .string(previewName), "name": .string("photo.jpg"),
                "bytes": .int(Int64(LegacyFactory.jpeg.count)), "description": .string("A red square"), "id": .string(ids["image"]!),
            ]),
        ]))
        let audio = questionBlocks[1]
        #expect(audio["type"]?.stringValue == "text" && audio["text"]?.stringValue == "")
        #expect(audio["fd"]?["kind"]?.stringValue == "audio" && audio["fd"]?["description"]?.stringValue == "Transcript: hello")
        #expect(audio["fd"]?["file"]?.stringValue == ConversationAttachmentFile.sha256Hex(LegacyFactory.m4a) + ".m4a")
        #expect(audio["fd"]?["bytes"]?.int64Value == Int64(LegacyFactory.m4a.count) && audio["fd"]?["name"]?.stringValue == "memo.m4a")
        let document = questionBlocks[2]
        #expect(document["fd"]?["kind"]?.stringValue == "document" && document["fd"]?["storageSuffix"]?.stringValue == "notes-suffix")
        #expect(document["fd"]?["name"]?.stringValue == "notes.txt" && document["fd"]?["id"]?.stringValue == ids["document"]!)
        #expect(questionBlocks[3] == .object(["type": .string("text"), "text": .string("Describe these files.")]))
        // Attachment bytes come back from the package files (the grouped tool holder's PNG sits on `ids["search"]`).
        for attachment in factory.attachments where !attachment.removed {
            let ownerId = attachment.messageId == foldedHolderId ? ids["search"]! : attachment.messageId
            let owner = try Self.line(data, ownerId)
            let block = try #require(Self.blocks(owner).first { $0["fd"]?["id"]?.stringValue == attachment.objectId })
            let file = try #require(block["fd"]?["file"]?.stringValue)
            let expected = attachment.type == "text" ? Data(attachment.representedDocument.utf8) : attachment.imageRepresentation
            #expect(converted.attachments[file] == expected, "\(attachment.type) \(attachment.name)")
            if !attachment.previewImageData.isEmpty {
                #expect(block["fd"]?["preview"]?.stringValue.flatMap { converted.attachments[$0] } == attachment.previewImageData)
            }
        }
        let referenced = Set(contents.lines.flatMap { Self.blocks($0.json) }.flatMap { [$0["fd"]?["file"]?.stringValue, $0["fd"]?["preview"]?.stringValue].compactMap { $0 } })
            .union([tree.meta["icon"]?.stringValue].compactMap { $0 })
        #expect(referenced == Set(converted.attachments.keys), "every stored file is referenced and nothing else is stored")

        // assistant (current version).
        let replyRow = Self.row(factory, ids["reply"]!)
        let reply = try Self.line(data, ids["reply"]!)
        #expect(Self.blocks(reply) == [
            .object(["type": .string("thinking"), "thinking": .string("Looking at the files.")]),
            .object(["type": .string("text"), "text": .string("Here is what I see.")]),
        ])
        let replyMessage = try #require(reply["message"])
        #expect(replyMessage["model"]?.stringValue == "deepseek-chat" && replyMessage["provider"]?.stringValue == "api.deepseek.com")
        #expect(replyMessage["api"]?.stringValue == "openai-completions" && replyMessage["stopReason"]?.stringValue == "stop")
        #expect(replyMessage["usage"] == ConversationErasure.zeroUsage)
        #expect(replyMessage["fd"] == .object(["modelId": .string("cloud-model"), "thinkingMs": .int(1500), "thinkingFolded": .bool(true)]))
        let currentVersionTime = try #require(FDConv.metadataValue(replyRow, "version_created_at") as? Double)
        #expect(replyMessage["timestamp"]?.int64Value == Int64(currentVersionTime.rounded()), "message timestamp is version_created_at")
        #expect(reply["timestamp"]?.stringValue == ConversationTimestamp.string(replyRow.creation), "record timestamp is the row's creation")

        // previous_versions: sibling records under the same user message (section 3, Ato 5186 point 4).
        let versions = tree.versions(of: ids["reply"]!.lowercased())
        #expect(versions.map(\.id) == [LegacyScenarios.oldestVersionId.lowercased(), LegacyScenarios.olderVersionId.lowercased()])
        for version in versions {
            #expect(version.parentId == ids["question"]!.lowercased())
            #expect(version.message?.fd?.versionOf == ids["reply"]!.lowercased())
            #expect(tree.line(id: version.id)?.rev == Self.ms(replyRow.modified))
        }
        let older = try Self.line(data, LegacyScenarios.olderVersionId)
        #expect(Self.blocks(older) == [
            .object(["type": .string("thinking"), "thinking": .string("Older thoughts.")]),
            .object(["type": .string("text"), "text": .string("An older answer.")]),
        ])
        #expect(older["message"]?["fd"] == .object(["thinkingMs": .int(250), "versionOf": .string(ids["reply"]!.lowercased())]))
        #expect(try Self.blocks(Self.line(data, LegacyScenarios.oldestVersionId)) == [.object(["type": .string("text"), "text": .string("The oldest answer.")])])
        #expect(tree.branchPoints(on: tree.activePath) == [ids["question"]!.lowercased()])

        // A group: the owner carries the calls in tool_call_index order, args text kept, extra fields kept.
        let ownerRow = Self.row(factory, ids["owner"]!)
        let owner = try Self.line(data, ids["owner"]!)
        let ownerMessage = try #require(owner["message"])
        #expect(Self.blocks(owner, type: "text").isEmpty, "a placeholder is not a text block")
        #expect(ownerMessage["fd"] == .object([
            "modelId": .string("responses-model"), "thinkingMs": .int(123), "placeholder": .string(LegacyScenarios.placeholder),
            "toolCallGroup": .string("GROUP-1"),
        ]))
        #expect(ownerMessage["stopReason"]?.stringValue == "toolUse" && ownerMessage["api"]?.stringValue == "openai-responses")
        let calls = Self.blocks(owner, type: "toolCall")
        #expect(calls.map { $0["id"]?.stringValue } == ["call_search", "call_fetch"])
        #expect(calls[0]["arguments"] == .object([:]) && calls[0]["argumentsError"]?.stringValue == "not json at all")
        #expect(calls[0]["fd"]?["argumentsText"]?.stringValue == "not json at all")
        #expect(calls[1]["arguments"] == .object(["url": .string("https://example.com/a?b=1")]))
        #expect(calls[1]["fd"]?["argumentsText"]?.stringValue == #"{"url":"https://example.com/a?b=1"}"#)
        #expect(calls[1]["fd"]?["extraFields"] == .object(["thought_signature": .string("c2ln"), "nested": .object(["a": .int(1)])]))
        let groupRows = [ids["owner"]!, ids["fetch"]!, ids["search"]!].map { Self.row(factory, $0) }
        #expect(owner["fd"]?["rev"]?.int64Value == groupRows.map { Self.ms($0.modified) }.max(), "composite rev")
        #expect(owner["fd"]?["rev"]?.int64Value ?? 0 >= Self.ms(ownerRow.modified))

        let fetch = try #require(Self.line(data, ids["fetch"]!)["message"])
        #expect(fetch == .object([
            "role": .string("toolResult"), "toolCallId": .string("call_fetch"), "toolName": .string("fetch_page"),
            "content": .array([.object(["type": .string("text"), "text": .string("Page text from example.com")])]),
            "details": .object(["fd": .object(["displayText": .string("Fetched example.com"), "state": .int(1)])]),
            "isError": .bool(false), "timestamp": .int(Self.ms(Self.row(factory, ids["fetch"]!).creation)),
        ]))
        let searchLine = try Self.line(data, ids["search"]!)
        let search = try #require(searchLine["message"])
        let searchTextBlocks = Self.blocks(searchLine, type: "text")
        #expect(searchTextBlocks == [.object(["type": .string("text"), "text": .string("Search failed: offline")])], "grouped without model_output: toolStatus.message")
        #expect(search["isError"] == .bool(true) && search["details"]?["fd"]?["state"] == .int(2))
        // The grouped tool attachment holder folded directly into the preceding toolResult (`ids["search"]`).
        #expect(Self.blocks(searchLine, type: "image").first?["fd"]?["file"]?.stringValue == ConversationAttachmentFile.sha256Hex(LegacyFactory.png) + ".png")
        let expectedSearchRev = max(Self.ms(Self.row(factory, ids["search"]!).modified), Self.ms(Self.row(factory, foldedHolderId).modified))
        #expect(searchLine["fd"]?["rev"]?.int64Value == expectedSearchRev, "composite rev includes folded holder")

        let answer = try #require(Self.line(data, ids["answer"]!)["message"])
        #expect(answer["model"]?.stringValue == "Qwen3-4B" && answer["provider"]?.stringValue == LegacyModelInfo.localProvider && answer["api"]?.stringValue == "")

        // hint and userAttachmentHint.
        #expect(try Self.line(data, ids["hint"]!) == .object([
            "type": .string("custom"), "customType": .string("flowdown.hint"), "id": .string(ids["hint"]!.lowercased()),
            "parentId": .string(ids["answer"]!.lowercased()), "timestamp": .string(ConversationTimestamp.string(Self.row(factory, ids["hint"]!).creation)),
            "data": .object(["text": .string("Model switched to Qwen3-4B.")]),
            "fd": .object(["rev": .int(Self.ms(Self.row(factory, ids["hint"]!).modified)), "pts": .int(Self.ms(Self.row(factory, ids["answer"]!).creation))]),
        ]))
        #expect(try Self.line(data, ids["legacyHint"]!)["data"] == .object(["text": .string("Attached 1 file."), "kind": .string("legacyAttachment")]))

        // webSearch: `<row>.call` 1 ms earlier, the replay text, the status in details.fd.webSearch.
        let webRow = Self.row(factory, ids["web"]!)
        let webCall = try Self.line(data, ids["web"]! + ".call")
        #expect(webCall["timestamp"]?.stringValue == ConversationTimestamp.string(milliseconds: Self.ms(webRow.creation) - 1))
        #expect(Self.blocks(webCall, type: "toolCall").map { $0["id"]?.stringValue } == ["call_web"])
        let web = try #require(Self.line(data, ids["web"]!)["message"])
        let searchJSON = #"{"title":"FlowDown \"6\" \/ news","url":"https:\/\/flowdown.ai\/news?a=1&b=2"}"#
        let expectedSearch = "<index>1</index>\n<title>FlowDown \"6\" / news</title>\n<url>https://flowdown.ai/news?a=1&b=2</url>\n<content>\(searchJSON)</content>\n"
            + "<index>2</index>\n<title>Second result</title>\n<url>https://example.org/</url>\n<content>{\"title\":\"Second result\",\"url\":\"https:\\/\\/example.org\\/\"}</content>"
        #expect(web["content"]?.arrayValue?.first?["text"]?.stringValue == expectedSearch)
        #expect(web["toolName"]?.stringValue == "web_search" && web["toolCallId"]?.stringValue == "call_web")
        let webStatus = try #require(web["details"]?["fd"]?["webSearch"])
        #expect(webStatus["queries"] == .array([.string("flowdown news"), .string("flowdown 6")]))
        #expect(webStatus["searchResults"]?.arrayValue?.count == 2 && webStatus["id"]?.stringValue == "11111111-2222-4333-8444-555555555555")

        // Legacy tool rows without a group: `<row>.call`, the fallback text, a running tool interrupted.
        #expect(try Self.blocks(Self.line(data, ids["oldTool"]! + ".call"), type: "toolCall").first?["fd"]?["argumentsText"]?.stringValue == #"{"x":1}"#)
        let oldTool = try #require(Self.line(data, ids["oldTool"]!)["message"])
        #expect(oldTool["content"]?.arrayValue?.first?["text"]?.stringValue == LegacyConversationConverter.LegacyText.emptyToolOutput)
        let running = try #require(Self.line(data, ids["running"]!)["message"])
        #expect(running["content"]?.arrayValue?.first?["text"]?.stringValue == "Tool call was interrupted.")
        #expect(running["isError"] == .bool(true) && running["details"]?["fd"] == .object(["displayText": .string("Tool call was interrupted."), "state": .int(2)]))

        // Error rows, the legacy "```\n" prefix too; a reasoning-only reply.
        let error = try #require(Self.line(data, ids["error"]!)["message"])
        #expect(error["stopReason"]?.stringValue == "error" && error["errorMessage"]?.stringValue == "The server returned 503.")
        #expect(error["content"]?.arrayValue?.last?["text"]?.stringValue == "```error\nThe server returned 503.", "the text stays")
        let legacyError = try #require(Self.line(data, ids["legacyError"]!)["message"])
        #expect(legacyError["stopReason"]?.stringValue == "error" && legacyError["errorMessage"]?.stringValue == "Legacy failure text.")
        let reasoningOnly = try Self.line(data, ids["reasoningOnly"]!)
        #expect(Self.blocks(reasoningOnly).map { $0["type"]?.stringValue } == ["thinking"] && reasoningOnly["message"]?["fd"]?["thinkingMs"] == .int(2000))

        // A group whose assistant row was removed: the erased reply keeps the group's calls (no text), as deleting a
        // reply does today, and no `<group>.call` is synthesized (review item 6: no fake fork with a device that kept it).
        #expect(FDConv.entry(data, id: "group-2.call") == nil)
        let orphanOwner = try Self.line(data, ids["orphanOwner"]!)
        #expect(Self.isErased(orphanOwner) && orphanOwner["message"]?["role"]?.stringValue == "assistant")
        #expect(Self.blocks(orphanOwner).map { $0["type"]?.stringValue } == ["toolCall"])
        #expect(Self.blocks(orphanOwner, type: "toolCall").map { $0["id"]?.stringValue } == ["call_orphan"])
        #expect(orphanOwner["message"]?["fd"] == .object(["toolCallGroup": .string("GROUP-2")]))
        #expect(orphanOwner["message"]?["stopReason"]?.stringValue == "toolUse")

        // Removed rows: erased in place, attachments gone, rev = deletion time.
        let removedTurn = try Self.line(data, ids["removedTurn"]!)
        #expect(Self.isErased(removedTurn) && Self.blocks(removedTurn).isEmpty)
        #expect(removedTurn["fd"]?["rev"]?.int64Value == Self.ms(Self.row(factory, ids["removedTurn"]!).modified))

        // select, title, meta (sections 2 and 5).
        let lastRow = Self.row(factory, ids["final"]!)
        let select = try Self.line(data, factory.conversationId + ".select")
        #expect(select["customType"]?.stringValue == "flowdown.select" && select["parentId"]?.stringValue == ids["final"]!.lowercased())
        #expect(select["timestamp"]?.stringValue == ConversationTimestamp.string(milliseconds: Self.ms(lastRow.creation) + 1))
        let title = try Self.line(data, factory.conversationId + ".title")
        #expect(title["parentId"]?.stringValue == factory.conversationId.lowercased() + ".select" && title["name"]?.stringValue == "Legacy Conversation")
        #expect(title["fd"]?["rev"]?.int64Value == Self.ms(factory.conversation.modified))
        let meta = try Self.line(data, factory.conversationId + ".meta")
        #expect(meta["parentId"]?.stringValue == factory.conversationId.lowercased() + ".title")
        #expect(meta["data"] == .object([
            "isFavorite": .bool(true), "autoRename": .bool(false), "icon": .string(ConversationAttachmentFile.sha256Hex(LegacyFactory.png) + ".png"),
        ]))
        #expect(tree.title == "Legacy Conversation" && tree.meta["isFavorite"] == .bool(true))
        #expect(tree.activeLeafId == factory.conversationId.lowercased() + ".select")
        #expect(contents.lines.last?.id == factory.conversationId.lowercased() + ".meta", "the last line is on the active branch, as pi reads it")

        // What the model sees: no hints, no erased rows, tool calls paired, nothing dropped by the safety net.
        let projection = tree.projection()
        Self.expectPaired(projection.messages)
        #expect(projection.droppedToolCallIds.isEmpty && projection.droppedToolResultIds.isEmpty)
        let liveRows = factory.messages.filter { !$0.removed && !["hint", "userAttachmentHint"].contains($0.role) && $0.objectId != foldedHolderId }
        let synthesized = 4 // web, oldTool, running `.call` records and the erased GROUP-2 reply that keeps its call
        #expect(projection.messages.count == liveRows.count + synthesized)
        #expect(projection.model?.modelId == "deepseek-chat")
    }

    @Test
    func `a removed conversation becomes a deletion marker, an empty one keeps its title and meta`() throws {
        var removed = LegacyFactory(title: "Gone")
        removed.add("user", "hello")
        removed.conversation.removed = true
        let converted = try Self.convert(removed)
        #expect(converted.isDeleted && converted.jsonl.isEmpty && converted.attachments.isEmpty)
        let root = FDConv.outputDirectory("deleted-marker").appendingPathComponent("Conversations", isDirectory: true)
        try? FileManager.default.removeItem(at: root.deletingLastPathComponent())
        try converted.write(toRoot: root)
        let marker = ConversationPackage.deletedMarkerURL(root: root, conversationId: converted.conversationId)
        #expect(marker.path.hasSuffix("/Deleted/" + removed.conversationId.lowercased()))
        #expect(FileManager.default.fileExists(atPath: marker.path))
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent(converted.relativePath).path))

        let empty = try Self.convert(LegacyFactory(title: "Empty"))
        let lines = ConversationFileContents.parse(empty.jsonl).lines
        #expect(lines.compactMap(\.id) == [empty.conversationId + ".title", empty.conversationId + ".meta"])
        #expect(lines[0].parentId == nil && lines[1].parentId == empty.conversationId + ".title")
        #expect(ConversationTree(data: empty.jsonl).activeLeafId == nil)
    }

    @Test
    func `a removed tool row with cleared metadata counts for the group it sits in, by position`() throws {
        let scenario = LegacyScenarios.toolGroup()
        var factory = scenario.factory
        let ids = scenario.ids
        let later = factory.base.addingTimeInterval(500)
        factory.remove(ids["second"]!, at: later)
        let infos = factory.messages.map(LegacyConversationConverter.RowInfo.init).sorted { $0.row.creation < $1.row.creation }
        LegacyConversationConverter.assignGroupsByPosition(infos)
        #expect(infos.first { $0.row.objectId == ids["second"]! }?.group == "GROUP-T")
        let data = try Self.convert(factory).jsonl
        let owner = try Self.line(data, ids["owner"]!)
        #expect(owner["fd"]?["rev"]?.int64Value == Self.ms(later), "the deletion bumps the owner's rev")
        #expect(Self.blocks(owner, type: "toolCall").map { $0["id"]?.stringValue } == ["call_1"])
        #expect(try Self.isErased(Self.line(data, ids["second"]!)))
        #expect(FDConv.entry(data, id: ids["second"]!.lowercased() + ".call") == nil, "a grouped row gets no call record of its own")

        // After the next user turn a removed tool row no longer belongs to the group.
        var outside = LegacyScenarios.toolGroup().factory
        let stray = outside.add("toolHint", metadata: ["tool_request": FDConv.toolRequest(id: "call_x", name: "lookup", args: "{}")])
        outside.remove(stray, at: later)
        let strayInfos = outside.messages.map(LegacyConversationConverter.RowInfo.init).sorted { $0.row.creation < $1.row.creation }
        LegacyConversationConverter.assignGroupsByPosition(strayInfos)
        #expect(strayInfos.first { $0.row.objectId == stray }?.group == nil)
        let strayData = try Self.convert(outside).jsonl
        #expect(try Self.isErased(Self.line(strayData, stray + ".call")) && Self.isErased(Self.line(strayData, stray)))
    }

    // MARK: Rows Without A Call (Ato 5198)

    @Test
    func `rows with a result but no call become display-only legacy steps, shown in place and never sent`() throws {
        let (factory, ids) = LegacyScenarios.legacySteps()
        let id = ids.mapValues { $0.lowercased() }
        let converted = try Self.convert(factory)
        let data = converted.jsonl
        let tree = ConversationTree(data: data)

        // A web search from before searching was a tool call: the whole status, for the step view.
        let search = try Self.line(data, ids["preSearch"]!)
        #expect(search["type"]?.stringValue == "custom" && search["customType"]?.stringValue == ConversationFileFormat.CustomType.legacyStep)
        #expect(search["parentId"]?.stringValue == id["turn"] && search["message"] == nil)
        #expect(try search["data"] == .object([
            "kind": .string("webSearch"), "toolStatusId": .string(Self.row(factory, ids["preSearch"]!).toolStatus.id.uuidString),
            "toolName": .string(""), "state": .int(0), "displayText": .string(""),
            // As read back from the file (a whole-number progress parses as an integer).
            "webSearch": ConversationJSON.parse(LegacyConversationConverter.Builder.webSearchJSON(LegacyScenarios.webSearchStatus).canonicalData()),
        ]))
        let status = try #require(search["data"]?["webSearch"])
        #expect(status["queries"] == .array([.string("flowdown news"), .string("flowdown 6")]) && status["proccessProgressPermille"] == .int(1000))
        #expect(status["proccessProgress"] == nil, "no fractional number in the file")
        let readBack = try #require(LegacyConversationConverter.webSearchStatus(status))
        #expect(readBack.queries == LegacyScenarios.webSearchStatus.queries && readBack.proccessProgress == 1 && readBack.searchResults.count == 2)
        // Fractional and failed (-1) progress go through permille and back.
        for (progress, permille) in [(0.4567, Int64(457)), (-1, -1000), (0, 0)] {
            var partial = LegacyScenarios.webSearchStatus
            partial.proccessProgress = progress
            let json = try ConversationJSON.parse(LegacyConversationConverter.Builder.webSearchJSON(partial).canonicalData())
            #expect(json["proccessProgressPermille"] == .int(permille))
            #expect(LegacyConversationConverter.webSearchStatus(json)?.proccessProgress == Double(permille) / 1000)
        }
        #expect(status["searchResults"]?.arrayValue?.first == .object(["title": .string(#"FlowDown "6" / news"#), "url": .string("https://flowdown.ai/news?a=1&b=2")]))

        // Older tool rows: status, text and model output; a running one is interrupted, as opening it does today.
        #expect(try Self.line(data, ids["oldStep"]!)["data"] == .object([
            "kind": .string("tool"), "toolStatusId": .string(Self.row(factory, ids["oldStep"]!).toolStatus.id.uuidString),
            "toolName": .string("old_tool"), "state": .int(1), "displayText": .string("Old tool finished"), "modelOutput": .string("old tool output"),
        ]))
        let running = try Self.line(data, ids["runningStep"]!)["data"]
        #expect(running?["state"] == .int(2) && running?["displayText"] == .string("Tool call was interrupted."))
        #expect(running?["modelOutput"] == .string("Tool call was interrupted.") && running?["toolName"] == .string("slow_old_tool"))

        // In a group: the real call stays with the owner and pairs with its result; the row without one is a step.
        #expect(try Self.blocks(Self.line(data, ids["owner"]!), type: "toolCall").map { $0["id"]?.stringValue } == ["call_l"])
        let groupStep = try Self.line(data, ids["groupStep"]!)
        #expect(groupStep["customType"]?.stringValue == ConversationFileFormat.CustomType.legacyStep)
        #expect(groupStep["data"]?["toolCallGroup"] == .string("GROUP-L") && groupStep["data"]?["state"] == .int(2) && groupStep["data"]?["toolName"] == .string("broken_tool"))

        // Removed rows: metadata kept, still a step (erased); metadata cleared, taken for a call and its result (erased).
        let removedStep = try Self.line(data, ids["removedStep"]!)
        #expect(Self.isErased(removedStep) && removedStep["type"]?.stringValue == "custom" && removedStep["data"] == nil)
        #expect(removedStep["customType"]?.stringValue == ConversationFileFormat.CustomType.legacyStep)
        #expect(try Self.isErased(Self.line(data, ids["removedSearch"]!)) && Self.isErased(Self.line(data, ids["removedSearch"]! + ".call")))

        // No tool result without its call anywhere in the file.
        #expect(FDConv.orphanToolResults(tree).isEmpty)
        let liveResults = ConversationFileContents.parse(data).lines.filter { !$0.isErased && $0.json["message"]?["role"]?.stringValue == "toolResult" }
        #expect(liveResults.compactMap(\.id) == [id["groupCall"]!])

        // Never sent: only the turns, the replies and the group's call and result reach the model.
        let projection = tree.projection()
        #expect(projection.droppedToolCallIds.isEmpty && projection.droppedToolResultIds.isEmpty)
        let sent = projection.entries.filter { !$0.messages.isEmpty }.map(\.entry.id)
        #expect(sent == ["turn", "answer", "toolTurn", "owner", "groupCall", "reply", "searchTurn", "final"].map { id[$0]! })

        // Shown in place, as today.
        let display = tree.displayItems()
        #expect(display.map(\.entry.id) == ["turn", "preSearch", "answer", "toolTurn", "oldStep", "runningStep", "owner", "groupCall", "groupStep", "reply", "searchTurn", "final"].map { id[$0]! })
        #expect(display.compactMap(\.legacyStep).count == 4)
        #expect(display.first { $0.entry.id == id["preSearch"] }?.legacyStep?["webSearch"]?["searchResults"]?.arrayValue?.count == 2)
        #expect(FDConv.piLastLinePath(tree) == FDConv.livePath(tree))

        // A device that still has the removed rows: the deletions win, in both orders, and the merge is this file.
        let live = try Self.convert(LegacyScenarios.legacySteps(removing: false).factory).jsonl
        #expect(try Self.line(live, ids["removedSearch"]!)["customType"]?.stringValue == ConversationFileFormat.CustomType.legacyStep)
        let merged = try ConversationMergeTests.expectAlgebra([data, live])
        #expect(merged == data)
        try FDConv.export("legacy-steps", converted)
    }

    @Test
    func `an erased assistant keeps its model when the removed row still names it`() throws {
        var f = LegacyFactory(title: "Erased model")
        f.add("user", "Hi")
        let kept = f.add("assistant", "Hello", metadata: ["model_id": "cloud-model"])
        f.add("user", "Again")
        let cleared = f.add("assistant", "Hello again", metadata: ["model_id": "cloud-model"])
        f.remove(kept, at: f.base.addingTimeInterval(100), clearMetadata: false)
        f.remove(cleared, at: f.base.addingTimeInterval(100))
        let data = try Self.convert(f).jsonl
        let keptLine = try Self.line(data, kept)
        #expect(Self.isErased(keptLine) && Self.blocks(keptLine).isEmpty)
        #expect(keptLine["message"]?["model"] == .string("deepseek-chat") && keptLine["message"]?["provider"] == .string("api.deepseek.com"))
        #expect(keptLine["message"]?["api"] == .string("openai-completions"))
        #expect(try Self.line(data, cleared)["message"]?["model"] == .string(""), "a cleared row does not say which model")
    }

    @Test
    func `previous versions of a reply that is the first record are siblings at the root`() throws {
        var f = LegacyFactory(title: "Root reply")
        let first = f.nextDate()
        let reply = f.add("assistant", "Welcome, second try.", metadata: [
            "previous_versions": [LegacyScenarios.version(LegacyScenarios.olderVersionId, "Welcome, first try.", at: first)],
        ])
        f.add("user", "Hello.")
        let data = try Self.convert(f).jsonl
        let version = try Self.line(data, LegacyScenarios.olderVersionId)
        #expect(version["parentId"] == .null && version["fd"]?["pts"] == nil)
        #expect(version["message"]?["fd"]?["versionOf"]?.stringValue == reply.lowercased())
        #expect(Self.blocks(version) == [.object(["type": .string("text"), "text": .string("Welcome, first try.")])])
        let tree = ConversationTree(data: data)
        #expect(tree.versions(of: reply.lowercased()).map(\.id) == [LegacyScenarios.olderVersionId.lowercased()])
        #expect(FDConv.entry(data, id: f.conversationId.lowercased() + ".select") != nil, "a conversation with versions gets its select")
        #expect(try ConversationMerge.normalize(data) == data)
        #expect(FDConv.piLastLinePath(tree) == FDConv.livePath(tree))
    }

    // MARK: 2. Devices With Inconsistent Legacy Data

    @Test
    func `Ato's example: A has m1 m2 m3, B only m1 m3, merged in any order the active branch is m1 m2 m3`() throws {
        var a = LegacyFactory(title: "m1 m2 m3")
        let m1 = a.add("user", "m1")
        let m2 = a.add("assistant", "m2")
        let m3 = a.add("user", "m3")
        var b = a
        b.drop(m2)
        let merged = try ConversationMergeTests.expectAlgebra([Self.convert(a).jsonl, Self.convert(b).jsonl])
        let tree = ConversationTree(data: merged)
        #expect(tree.activePath.map(\.id) == [m1, m2, m3].map { $0.lowercased() })
        #expect(tree.branchPoints(on: tree.activePath).isEmpty)
        #expect(try merged == Self.convert(a).jsonl, "B adds nothing A does not have")
        try FDConv.export("merged-m1-m2-m3", jsonl: merged, conversationId: a.conversationId.lowercased(), creationMilliseconds: Self.ms(a.conversation.creation))
    }

    @Test
    func `an extra deletion on one device wins, with three devices and in any merge order`() throws {
        var a = LegacyFactory(title: "Extra deletion")
        let m1 = a.add("user", "m1")
        let m2 = a.add("assistant", "m2")
        let m3 = a.add("user", "m3")
        let m4 = a.add("assistant", "m4")
        var b = a
        var c = a
        a.remove(m2, at: a.base.addingTimeInterval(100))
        c.drop(m2)
        c.drop(m4)
        let merged = try ConversationMergeTests.expectAlgebra([Self.convert(a).jsonl, Self.convert(b).jsonl, Self.convert(c).jsonl])
        let tree = ConversationTree(data: merged)
        #expect(tree.activePath.map(\.id) == [m1, m2, m3, m4].map { $0.lowercased() })
        #expect(try Self.isErased(Self.line(merged, m2)))
        #expect(tree.projection().messages.compactMap { $0["content"]?.arrayValue?.first?["text"]?.stringValue } == ["m1", "m3", "m4"])
        b = a
        #expect(try ConversationMerge.merge([Self.convert(b).jsonl, merged]).data == merged)
    }

    @Test
    func `an extra previous version on one device wins, in any merge order`() throws {
        var b = LegacyFactory(title: "Extra version")
        let turn = b.add("user", "Write a haiku.")
        let reply = b.add("assistant", "First haiku.")
        let next = b.add("user", "Again.")
        var a = b
        let versionId = "C0FFEE00-0000-4000-8000-000000000001"
        let replyCreation = Self.row(b, reply).creation
        a.update(reply) { row in
            row.document = "Second haiku."
            row.modified = row.modified.addingTimeInterval(60)
            row.metadata = FDConv.metadata([
                "previous_versions": [LegacyScenarios.version(versionId, "First haiku.", at: replyCreation)],
                "version_created_at": LegacyScenarios.milliseconds(replyCreation.addingTimeInterval(30)),
            ])
        }
        let merged = try ConversationMergeTests.expectAlgebra([Self.convert(a).jsonl, Self.convert(b).jsonl])
        let tree = ConversationTree(data: merged)
        #expect(tree.versions(of: reply.lowercased()).map(\.id) == [versionId.lowercased()])
        #expect(try Self.blocks(Self.line(merged, reply), type: "text").first?["text"]?.stringValue == "Second haiku.")
        #expect(tree.activePath.map(\.id) == [turn, reply, next].map { $0.lowercased() } + [a.conversationId.lowercased() + ".select"])
        #expect(tree.branchPoints(on: tree.activePath) == [turn.lowercased()])
        try FDConv.export("merged-extra-version", jsonl: merged, conversationId: a.conversationId.lowercased(), creationMilliseconds: Self.ms(a.conversation.creation))
    }

    @Test
    func `the select of the longer chain wins: one device has an extra row, the other a later deletion elsewhere`() throws {
        let scenario = LegacyScenarios.versions()
        var b = scenario.factory
        let ids = scenario.ids.mapValues { $0.lowercased() }
        let hint = b.add("hint", "Model switched.")
        var a = b
        let extra = a.add("user", "One more question.")
        // B has not received the extra row yet, and deleted the hint later than anything A changed.
        b.remove(hint, at: b.base.addingTimeInterval(900))
        let fileA = try Self.convert(a).jsonl
        let fileB = try Self.convert(b).jsonl
        let selectId = a.conversationId.lowercased() + ".select"
        #expect(try Self.line(fileA, selectId)["fd"] == .object(["pts": .int(Self.ms(Self.row(a, extra).creation))]), "no rev: the chain end decides")
        #expect(try Self.line(fileB, selectId)["parentId"]?.stringValue == hint.lowercased())

        let merged = try ConversationMergeTests.expectAlgebra([fileA, fileB])
        let tree = ConversationTree(data: merged)
        #expect(try Self.line(merged, selectId)["parentId"]?.stringValue == extra.lowercased())
        #expect(try Self.isErased(Self.line(merged, hint)), "B's deletion still wins")
        #expect(tree.activeLeafId == selectId)
        #expect(tree.activePath.map(\.id) == [ids["turn"]!, ids["reply"]!, ids["next"]!, ids["nextReply"]!, hint.lowercased(), extra.lowercased(), selectId])
        #expect(tree.branchPoints(on: tree.activePath) == [ids["turn"]!], "only the previous versions fork; no fork where the select was")
        #expect(FDConv.piLastLinePath(tree) == FDConv.livePath(tree), "pi's last line is on the same branch")
        #expect(FDConv.livePath(tree).contains(extra.lowercased()))
        try FDConv.export("merged-longer-chain-select", jsonl: merged, conversationId: a.conversationId.lowercased(), creationMilliseconds: Self.ms(a.conversation.creation))
    }

    /// Review round 4, small item: the select comes 1 ms after the chain end and after every previous version, so a
    /// version dated later than the last row (its `createdAt` comes from metadata) does not become the leaf.
    @Test
    func `the select comes after every version, so a version dated after the last row is not the leaf`() throws {
        var f = LegacyFactory(title: "Late version")
        let turn = f.add("user", "Write a haiku.")
        let replyDate = f.nextDate()
        let reply = f.add("assistant", "Second haiku.", metadata: [
            "previous_versions": [LegacyScenarios.version(LegacyScenarios.olderVersionId, "First haiku.", at: replyDate.addingTimeInterval(3600))],
        ], at: replyDate)
        let next = f.add("user", "Nice.")
        let data = try Self.convert(f).jsonl
        let versionMs = try #require(ConversationFileContents.parse(data).lines.first { $0.id == LegacyScenarios.olderVersionId.lowercased() }?.timestampMilliseconds)
        #expect(versionMs > Self.ms(Self.row(f, next).creation), "the version is dated after the last row")
        let selectId = f.conversationId.lowercased() + ".select"
        let select = try Self.line(data, selectId)
        #expect(select["parentId"]?.stringValue == next.lowercased())
        #expect(select["timestamp"]?.stringValue == ConversationTimestamp.string(milliseconds: versionMs + 1))
        let tree = ConversationTree(data: data)
        #expect(tree.activeLeafId == selectId)
        #expect(tree.activePath.map(\.id) == [turn, reply, next].map { $0.lowercased() } + [selectId])
        #expect(tree.branchPoints(on: tree.activePath) == [turn.lowercased()])
        #expect(FDConv.piLastLinePath(tree) == FDConv.livePath(tree))
        #expect(try ConversationMerge.normalize(data) == data)
        try FDConv.export("late-version-select", jsonl: data, conversationId: f.conversationId.lowercased(), creationMilliseconds: Self.ms(f.conversation.creation))
    }

    /// Review round 4, small item: a record that does not encode fails the whole conversation, never a file a record
    /// short. One record at a time is made to fail: a row, a synthesized call, a previous version, the select, the title.
    @Test
    func `one record that does not encode fails the whole conversation`() throws {
        struct Refused: Error, Equatable { let id: String }
        let (factory, ids) = LegacyScenarios.rich()
        let targets = [ids["answer"]!, ids["web"]! + ".call", LegacyScenarios.olderVersionId, factory.conversationId + ".select", factory.conversationId + ".title"].map { $0.lowercased() }
        for target in targets {
            #expect(throws: Refused(id: target)) {
                try LegacyConversationConverter.convert(factory.snapshot, models: FDConv.models) { entry in
                    if entry.id == target { throw Refused(id: target) }
                    return try ConversationLine(encoding: entry)
                }
            }
        }
        let expected = try Self.convert(factory).jsonl
        let converted = try LegacyConversationConverter.convert(factory.snapshot, models: FDConv.models) { try ConversationLine(encoding: $0) }
        #expect(converted.jsonl == expected)
    }

    // MARK: Ato 5186

    @Test
    func `A deletes one tool row of a group and B does not: both orders give the same bytes and no lone call`() throws {
        for clearMetadata in [true, false] {
            let scenario = LegacyScenarios.toolGroup()
            var a = scenario.factory
            let ids = scenario.ids
            let b = a
            a.remove(ids["second"]!, at: a.base.addingTimeInterval(300), clearMetadata: clearMetadata)
            let fileA = try Self.convert(a).jsonl
            let fileB = try Self.convert(b).jsonl
            let merged = try ConversationMergeTests.expectAlgebra([fileA, fileB])
            #expect(try ConversationMerge.merge([fileA, fileB]).data == ConversationMerge.merge([fileB, fileA]).data)
            let owner = try Self.line(merged, ids["owner"]!)
            #expect(Self.blocks(owner, type: "toolCall").map { $0["id"]?.stringValue } == ["call_1"], "the later deletion wins (metadata cleared: \(clearMetadata))")
            #expect(try Self.isErased(Self.line(merged, ids["second"]!)))
            let projection = ConversationTree(data: merged).projection()
            Self.expectPaired(projection.messages)
            #expect(projection.droppedToolCallIds.isEmpty, "the composite rev already removed the call")
            Self.expectPaired(ConversationTree(data: merged).displayItems().compactMap { item in item.message.flatMap { try? ConversationJSONCoding.encode($0) } })
            if clearMetadata {
                try FDConv.export("ato5186-tool-row", jsonl: merged, conversationId: a.conversationId.lowercased(), creationMilliseconds: Self.ms(a.conversation.creation))
            }
        }
    }

    @Test
    func `A deletes a reply that has previous versions and B does not: the versions are erased after merging`() throws {
        let scenario = LegacyScenarios.versions()
        var a = scenario.factory
        let ids = scenario.ids
        let b = a
        a.remove(ids["reply"]!, at: a.base.addingTimeInterval(300))
        let fileA = try Self.convert(a).jsonl
        let fileB = try Self.convert(b).jsonl
        #expect(FDConv.entry(fileA, id: LegacyScenarios.olderVersionId.lowercased()) == nil, "A has no versions left to write")
        let merged = try ConversationMergeTests.expectAlgebra([fileA, fileB])
        #expect(try Self.isErased(Self.line(merged, ids["reply"]!)))
        for versionId in [LegacyScenarios.olderVersionId, LegacyScenarios.oldestVersionId] {
            let version = try Self.line(merged, versionId)
            #expect(Self.isErased(version) && version["fd"]?["erasedBy"]?.stringValue == ids["reply"]!.lowercased())
            #expect(version["message"]?["fd"]?["versionOf"]?.stringValue == ids["reply"]!.lowercased())
            #expect(Self.blocks(version).isEmpty)
        }
        let tree = ConversationTree(data: merged)
        #expect(tree.versions(of: ids["reply"]!.lowercased()).isEmpty)
        let texts = tree.projection().messages.compactMap { $0["content"]?.arrayValue?.first?["text"]?.stringValue }
        #expect(texts == ["Write a haiku.", "Nice.", "Thank you."])
        try FDConv.export("ato5186-versions", jsonl: merged, conversationId: a.conversationId.lowercased(), creationMilliseconds: Self.ms(a.conversation.creation))
    }

    @Test
    func `A deletes a user message with attachments and B does not: the message and its attachments are erased after merging`() throws {
        let scenario = LegacyScenarios.attachments()
        var a = scenario.factory
        let ids = scenario.ids
        let b = a
        a.remove(ids["turn"]!, at: a.base.addingTimeInterval(300))
        let convertedA = try Self.convert(a)
        let convertedB = try Self.convert(b)
        let lineA = try Self.line(convertedA.jsonl, ids["turn"]!)
        #expect(lineA["fd"]?["rev"]?.int64Value == Self.ms(a.base.addingTimeInterval(300)), "rev covers the attachment rows")
        let merged = try ConversationMergeTests.expectAlgebra([convertedA.jsonl, convertedB.jsonl])
        let turn = try Self.line(merged, ids["turn"]!)
        #expect(Self.isErased(turn) && Self.blocks(turn).isEmpty)
        let files = ConversationFileContents.parse(merged).lines.flatMap { Self.blocks($0.json) }.compactMap { $0["fd"]?["file"]?.stringValue }
        #expect(files.isEmpty, "no record refers to the attachment files any more")
        #expect(convertedA.attachments.isEmpty && convertedB.attachments.count == 3)
        try FDConv.export("ato5186-attachments", jsonl: merged, conversationId: a.conversationId.lowercased(), creationMilliseconds: Self.ms(a.conversation.creation))

        // Even if A's attachment rows were deleted later than the message row, the later time wins.
        var late = LegacyScenarios.attachments().factory
        late.remove(ids["turn"]!, at: late.base.addingTimeInterval(300))
        let lateDeletion = late.base.addingTimeInterval(400)
        late.replaceAttachments { $0.modified = lateDeletion }
        #expect(try Self.line(Self.convert(late).jsonl, ids["turn"]!)["fd"]?["rev"]?.int64Value == Self.ms(late.base.addingTimeInterval(400)))
    }

    /// Review item 6: one device deleted a reply that called tools, the other did not. The deleting device erases the
    /// reply with its calls kept (no synthesized `<group>.call`), so the results hang under the same record on both
    /// devices: after merging, in both orders, there is no fork and no call without its result. With the row's metadata
    /// kept, and cleared by the launch clean-up (the group is then found by position).
    @Test
    func `A deletes a reply that called tools and B does not: no fork and no call without its result after merging`() throws {
        for clearMetadata in [true, false] {
            let (b, ids) = LegacyScenarios.toolGroup()
            var a = b
            a.remove(ids["owner"]!, at: a.base.addingTimeInterval(300), clearMetadata: clearMetadata)
            let convertedA = try Self.convert(a)
            let fileA = convertedA.jsonl
            let fileB = try Self.convert(b).jsonl
            #expect(ConversationFileContents.parse(fileA).lines.allSatisfy { !($0.id ?? "").hasSuffix(".call") }, "no synthesized call (clearMetadata \(clearMetadata))")
            let ownerA = try Self.line(fileA, ids["owner"]!)
            #expect(Self.isErased(ownerA) && Self.blocks(ownerA).map { $0["type"]?.stringValue } == ["toolCall", "toolCall"])
            #expect(Self.blocks(ownerA, type: "toolCall").map { $0["id"]?.stringValue } == ["call_1", "call_2"])
            #expect(ownerA["message"]?["fd"] == .object(["toolCallGroup": .string("GROUP-T")]))
            for id in ["first", "second", "answer", "next"] {
                // With the metadata cleared A finds the owner by position, a guess: the row hung on it has no fd.pts.
                let lineA = try Self.line(fileA, ids[id]!)
                let lineB = try Self.line(fileB, ids[id]!)
                if clearMetadata, id == "first" {
                    #expect(lineA["fd"]?["pts"] == nil && lineB["fd"]?["pts"] != nil)
                    #expect(Self.withoutPts(lineA) == Self.withoutPts(lineB), "first is the same record on both devices but for fd.pts")
                } else {
                    #expect(lineA == lineB, "\(id) is the same record on both devices")
                }
            }

            let merged = try ConversationMergeTests.expectAlgebra([fileA, fileB])
            let tree = ConversationTree(data: merged)
            #expect(tree.branchPoints(on: tree.activePath).isEmpty, "no fork (clearMetadata \(clearMetadata))")
            #expect(tree.activePath.map(\.id) == ["turn", "owner", "first", "second", "answer", "next"].map { ids[$0]!.lowercased() })
            #expect(FDConv.orphanToolResults(tree).isEmpty)
            let owner = try Self.line(merged, ids["owner"]!)
            #expect(Self.isErased(owner) && Self.blocks(owner, type: "toolCall").count == 2, "the deletion wins and keeps the calls")
            let projection = tree.projection()
            #expect(projection.droppedToolCallIds.isEmpty && projection.droppedToolResultIds.isEmpty)
            Self.expectPaired(projection.messages)
            #expect(projection.messages.compactMap { $0["role"]?.stringValue } == ["user", "assistant", "toolResult", "toolResult", "assistant", "user"])
            #expect(FDConv.piLastLinePath(tree) == FDConv.livePath(tree))
            if clearMetadata {
                try FDConv.export("ato-item6-deleted-reply-one-device", jsonl: merged, conversationId: convertedA.conversationId, creationMilliseconds: convertedA.creationMilliseconds)
            }
        }
    }

    static func toolRow(_ factory: inout LegacyFactory, call: String, index: Int, group: String = "GROUP-T") -> String {
        factory.add("toolHint", metadata: [
            "tool_request": FDConv.toolRequest(id: call, name: "lookup", args: #"{"q":"\#(call)"}"#),
            "tool_call_group": group, "tool_call_index": index, "model_output": "output of \(call)",
        ], toolStatus: .init(name: "lookup", state: 1, message: "Looked up \(call)"))
    }

    /// Review round 4, item 2, case A: one device never got the reply row of a tool group, so it writes the calls in a
    /// stand-in `<group>.call`; the other has the reply (kept, or deleted with its metadata cleared or kept). A row hung on
    /// a stand-in carries the stand-in's own `fd.pts` (the time of the record before it), below the reply's time, so the
    /// version that hangs the results under the real reply wins. The stand-in is left with no results, a hollow
    /// assistant: after merging, in any order, no fork, nothing empty shown or sent, no call dropped.
    ///
    /// Round 5: when the reply was deleted with its metadata cleared, the other device takes it for the owner by position
    /// only, a guess, and its row hung there has no `fd.pts`: the stand-in's version wins, the results hang under the
    /// stand-in (it holds the same calls), and the deleted reply is the one left hollow. The view is the same.
    @Test
    func `one device never got the reply that called tools: after merging the results hang under the real reply`() throws {
        for change in ["kept", "deleted, metadata cleared", "deleted, metadata kept"] {
            let scenario = LegacyScenarios.toolGroup()
            var b = scenario.factory
            let ids = scenario.ids
            let id = ids.mapValues { $0.lowercased() }
            var a = b
            a.drop(ids["owner"]!)
            switch change {
            case "deleted, metadata cleared": b.remove(ids["owner"]!, at: b.base.addingTimeInterval(300))
            case "deleted, metadata kept": b.remove(ids["owner"]!, at: b.base.addingTimeInterval(300), clearMetadata: false)
            default: break
            }
            let convertedA = try Self.convert(a)
            let fileA = convertedA.jsonl
            let fileB = try Self.convert(b).jsonl
            let standIn = "group-t.call"
            let turnTime = Self.ms(Self.row(b, ids["turn"]!).creation)
            let standInLine = try Self.line(fileA, standIn)
            #expect(Self.blocks(standInLine, type: "toolCall").map { $0["id"]?.stringValue } == ["call_1", "call_2"])
            #expect(standInLine["parentId"]?.stringValue == id["turn"] && standInLine["fd"]?["pts"]?.int64Value == turnTime)
            let firstA = try Self.line(fileA, ids["first"]!)
            #expect(firstA["parentId"]?.stringValue == standIn && firstA["fd"]?["pts"]?.int64Value == turnTime, "hung on a stand-in: its place as fd.pts (\(change))")
            let guessed = change == "deleted, metadata cleared"
            let firstB = try Self.line(fileB, ids["first"]!)
            #expect(firstB["fd"]?["pts"]?.int64Value == (guessed ? nil : Self.ms(Self.row(b, ids["owner"]!).creation)), "\(change)")
            // On A alone the stand-in carries the calls: nothing is left out.
            let alone = ConversationTree(data: fileA).projection()
            #expect(alone.hollowAssistantIds.isEmpty && alone.droppedToolCallIds.isEmpty && alone.droppedToolResultIds.isEmpty)
            Self.expectPaired(alone.messages)

            let merged = try ConversationMergeTests.expectAlgebra([fileA, fileB])
            let tree = ConversationTree(data: merged)
            // The record the results hang under, and the one left hollow beside it.
            let holder = guessed ? standIn : id["owner"]!
            let hollow = guessed ? id["owner"]! : standIn
            #expect(try Self.line(merged, ids["first"]!)["parentId"]?.stringValue == holder, "the results hang under \(holder) (\(change))")
            #expect(Set(tree.children(of: id["turn"]!).map(\.id)) == [id["owner"]!, standIn])
            let path = [id["turn"]!, holder] + ["first", "second", "answer", "next"].map { id[$0]! }
            #expect(tree.activePath.map(\.id) == path)
            #expect(tree.branchPoints(on: tree.activePath).isEmpty, "the record left with no results is no fork (\(change))")
            let projection = tree.projection()
            #expect(projection.droppedToolCallIds.isEmpty && projection.droppedToolResultIds.isEmpty && projection.hollowAssistantIds.isEmpty)
            Self.expectPaired(projection.messages)
            #expect(projection.messages.compactMap { $0["role"]?.stringValue } == ["user", "assistant", "toolResult", "toolResult", "assistant", "user"])
            #expect(tree.displayItems().map(\.entry.id) == path)
            #expect(FDConv.orphanToolResults(tree).isEmpty)
            #expect(FDConv.piLastLinePath(tree) == FDConv.livePath(tree))
            // The hollow record's own branch, were it selected: nothing empty shown or sent, no call counted as dropped.
            let hollowBranch = tree.projection(leafId: hollow)
            #expect(hollowBranch.hollowAssistantIds == [hollow] && hollowBranch.droppedToolCallIds.isEmpty)
            #expect(hollowBranch.messages.compactMap { $0["role"]?.stringValue } == ["user"])
            #expect(tree.displayItems(leafId: hollow).map(\.entry.id) == [id["turn"]!])
            #expect(tree.leafId(below: hollow) == nil, "nothing on it to open")
            if change == "kept" {
                try FDConv.export("item2-stand-in-call-merged", jsonl: merged, conversationId: convertedA.conversationId, creationMilliseconds: convertedA.creationMilliseconds)
            }
        }
    }

    /// Review round 4, item 2, case B: a device missing the rows between an earlier deleted reply and a tool group (the
    /// next question and the real reply; or just the reply, when it was a retry of the same question) takes the deleted
    /// reply for the group's owner by position. That guess keeps the calls and its own `fd.pts` (round 5: without it a
    /// device that misses the tool rows would win with a version that holds no calls, Ato's examples below); the row hung
    /// on it has no `fd.pts`, so the device with the rows wins with its version of the row: after merging, in any order,
    /// the results hang under the real reply and nothing empty is shown or sent. The deleted reply keeps the guessed
    /// calls (equal ranks: the version that kept more tool calls wins) and is left hollow: out of the view and the request,
    /// no fork, no call dropped. Each call id is then in the file twice, once on the hollow reply. The same when the
    /// guessing device deleted the reply later.
    @Test
    func `a device missing the turn before a tool group takes an earlier deleted reply for its owner: merging keeps the real reply`() throws {
        for retry in [false, true] {
            for deletedLaterOnA in [false, true] {
                let (rows, ids) = Self.guessedOwnerRows(retry: retry)
                let (u1, x, r, t1, t2, answer, next) = (ids["u1"]!, ids["x"]!, ids["r"]!, ids["t1"]!, ids["t2"]!, ids["answer"]!, ids["next"]!)
                let u2 = ids["u2"]
                var b = rows
                b.remove(x, at: Self.deletionTime(rows))
                var a = rows
                a.remove(x, at: Self.deletionTime(rows).addingTimeInterval(deletedLaterOnA ? 100 : 0))
                a.drop(r)
                if let u2 { a.drop(u2) }
                let label = "retry \(retry), deleted later on A \(deletedLaterOnA)"
                let convertedA = try Self.convert(a)
                let fileA = convertedA.jsonl
                let fileB = try Self.convert(b).jsonl
                let xA = try Self.line(fileA, x)
                #expect(Self.blocks(xA, type: "toolCall").map { $0["id"]?.stringValue } == ["call_1", "call_2"], "A takes the deleted reply for the owner")
                #expect(xA["fd"]?["pts"]?.int64Value == Self.ms(Self.row(a, u1).creation), "the guessed owner keeps its own fd.pts")
                #expect(try Self.line(fileA, t1)["fd"]?["pts"] == nil, "the row hung on a guess has none")
                #expect(try Self.blocks(Self.line(fileB, x)).isEmpty)

                let merged = try ConversationMergeTests.expectAlgebra([fileA, fileB])
                let tree = ConversationTree(data: merged)
                #expect(try Self.blocks(Self.line(merged, x), type: "toolCall").count == 2, "the deleted reply keeps the guessed calls (\(label))")
                let callIds = ConversationFileContents.parse(merged).lines.flatMap { Self.blocks($0.json, type: "toolCall") }.compactMap { $0["id"]?.stringValue }
                #expect(callIds.sorted() == ["call_1", "call_1", "call_2", "call_2"], "on the hollow reply and on the real one (\(label))")
                #expect(try Self.line(merged, t1)["parentId"]?.stringValue == r.lowercased(), "\(label)")
                let path = ([u1, x] + (u2.map { [$0] } ?? []) + [r, t1, t2, answer, next]).map { $0.lowercased() }
                #expect(tree.activePath.map(\.id) == path)
                #expect(tree.branchPoints(on: tree.activePath).isEmpty)
                let roles = (retry ? ["user"] : ["user", "user"]) + ["assistant", "toolResult", "toolResult", "assistant", "user"]
                let projection = tree.projection()
                #expect(projection.hollowAssistantIds == [x.lowercased()], "left out as hollow (\(label))")
                #expect(projection.droppedToolCallIds.isEmpty && projection.droppedToolResultIds.isEmpty)
                #expect(projection.messages.compactMap { $0["role"]?.stringValue } == roles)
                Self.expectPaired(projection.messages)
                #expect(!tree.displayItems().contains { $0.entry.id == x.lowercased() }, "no empty reply in the view")
                #expect(FDConv.orphanToolResults(tree).isEmpty)
                #expect(FDConv.piLastLinePath(tree) == FDConv.livePath(tree))
                let name = "item2-owner-by-position-\(retry ? "retry" : "next-question")-\(deletedLaterOnA ? "hollow" : "merged")"
                try FDConv.export(name, jsonl: merged, conversationId: convertedA.conversationId, creationMilliseconds: convertedA.creationMilliseconds)
            }
        }
    }

    // MARK: Review Round 5, Item 2

    /// The rows of Ato's round 5 examples (case B above): a plain answer x, the next question u2 (none for a retry), the
    /// reply r that called two tools, its tool rows t1 and t2, the answer and a follow-up. Callers delete x (when, and
    /// whether its metadata is cleared, differs per device) and drop the rows a device never got.
    static func guessedOwnerRows(retry: Bool = false) -> (factory: LegacyFactory, ids: [String: String]) {
        var f = LegacyFactory(title: retry ? "Guessed owner, retry" : "Guessed owner, next question")
        var ids: [String: String] = [:]
        ids["u1"] = f.add("user", "First question.")
        ids["x"] = f.add("assistant", "A plain answer.", metadata: ["model_id": "cloud-model"])
        if !retry { ids["u2"] = f.add("user", "Look up two things.") }
        ids["r"] = f.add("assistant", "Looking them up.", metadata: ["tool_call_group": "GROUP-T", "model_id": "cloud-model"])
        ids["t1"] = toolRow(&f, call: "call_1", index: 0)
        ids["t2"] = toolRow(&f, call: "call_2", index: 1)
        ids["answer"] = f.add("assistant", "Here are both.", metadata: ["model_id": "cloud-model"])
        ids["next"] = f.add("user", "Thanks.")
        return (f, ids)
    }

    static func deletionTime(_ factory: LegacyFactory) -> Date { factory.base.addingTimeInterval(300) }

    /// After merging: no tool result without its call, nothing dropped on the active branch, and the results of `calls`
    /// reach the model and the view.
    static func expectResultsKept(_ tree: ConversationTree, calls: [String], _ label: String, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(FDConv.orphanToolResults(tree).isEmpty, "no tool result without its call (\(label))", sourceLocation: sourceLocation)
        let projection = tree.projection()
        #expect(
            projection.droppedToolCallIds.isEmpty && projection.droppedToolResultIds.isEmpty,
            "dropped calls \(projection.droppedToolCallIds), results \(projection.droppedToolResultIds) (\(label))", sourceLocation: sourceLocation,
        )
        expectPaired(projection.messages, sourceLocation: sourceLocation)
        let sent = projection.messages.filter { $0["role"]?.stringValue == "toolResult" }.compactMap { $0["toolCallId"]?.stringValue }
        #expect(sent == calls, "results sent \(sent) (\(label))", sourceLocation: sourceLocation)
        let shown = tree.displayItems().filter { $0.message?.role == "toolResult" }.count
        #expect(shown == calls.count, "results shown \(shown) (\(label))", sourceLocation: sourceLocation)
    }

    /// Ato round 5, example 1: the guess is right. A has every row of `rich()`; E misses only the tool row of GROUP-2,
    /// whose reply was deleted with its metadata cleared (A finds the owner by position). After merging, in any order,
    /// the result stays paired: the merge is A's file.
    @Test
    func `round 5 example 1: a device missing one tool row does not orphan the result under a rightly guessed owner`() throws {
        let (a, ids) = LegacyScenarios.rich()
        var e = a
        e.drop(ids["orphanCall"]!)
        let convertedA = try Self.convert(a)
        let fileA = convertedA.jsonl
        let fileE = try Self.convert(e).jsonl
        #expect(try Self.blocks(Self.line(fileA, ids["orphanOwner"]!), type: "toolCall").count == 1, "A takes the deleted reply for the owner")
        #expect(try Self.blocks(Self.line(fileE, ids["orphanOwner"]!)).isEmpty)
        let merged = try ConversationMergeTests.expectAlgebra([fileA, fileE])
        #expect(merged == fileA, "A has every row, so the merge is A's file")
        let tree = ConversationTree(data: merged)
        #expect(FDConv.orphanToolResults(tree).isEmpty)
        #expect(tree.projection().messages == ConversationTree(data: fileA).projection().messages)
        #expect(tree.projection().messages.contains { $0["toolCallId"]?.stringValue == "call_orphan" })
        try FDConv.export("round5-example1-merged", jsonl: merged, attachments: convertedA.attachments, conversationId: convertedA.conversationId, creationMilliseconds: convertedA.creationMilliseconds)
    }

    /// Ato round 5, example 2: B has the reply r but not its tool rows; A has the tool rows but not r (nor u2), and takes
    /// the deleted x for their owner. After merging, in any order, the results stay paired; also when B still has x's
    /// metadata (its launch clean-up has not cleared it yet), so its erased x keeps the model.
    @Test
    func `round 5 example 2: one device has the reply, the other the tool rows under a guessed owner: the results stay paired`() throws {
        for retry in [false, true] {
            for keepsMetadata in [false, true] {
                let (rows, ids) = Self.guessedOwnerRows(retry: retry)
                var a = rows
                a.remove(ids["x"]!, at: Self.deletionTime(rows))
                a.drop(ids["r"]!)
                if let u2 = ids["u2"] { a.drop(u2) }
                var b = rows
                b.remove(ids["x"]!, at: Self.deletionTime(rows), clearMetadata: !keepsMetadata)
                b.drop(ids["t1"]!)
                b.drop(ids["t2"]!)
                let label = "retry \(retry), B keeps x's metadata \(keepsMetadata)"
                let convertedA = try Self.convert(a)
                #expect(try Self.blocks(Self.line(convertedA.jsonl, ids["x"]!), type: "toolCall").count == 2, "A takes x for the owner (\(label))")
                let merged = try ConversationMergeTests.expectAlgebra([convertedA.jsonl, Self.convert(b).jsonl])
                let tree = ConversationTree(data: merged)
                Self.expectResultsKept(tree, calls: ["call_1", "call_2"], label)
                #expect(Array(tree.activePath.map(\.id).suffix(4)) == ["t1", "t2", "answer", "next"].map { ids[$0]!.lowercased() }, "\(label)")
                if !retry, !keepsMetadata {
                    try FDConv.export("round5-example2-merged", jsonl: merged, conversationId: convertedA.conversationId, creationMilliseconds: convertedA.creationMilliseconds)
                }
            }
        }
    }

    /// Ato round 5, example 3: P has the next question u2 but not the reply r, so it writes the stand-in `group-t.call`
    /// under u2; Q has neither, so it takes the deleted x for the owner. A row hung on the stand-in ranks above one hung
    /// on the guess, so after merging, in any order, the results hang under the stand-in, u2 is on the active branch, and
    /// x (keeping Q's guessed calls) is left hollow. With a third device that has every row (B), the active branch is B's.
    @Test
    func `round 5 example 3: a stand-in on one device and a guessed owner on another keep the results paired`() throws {
        let (rows, ids) = Self.guessedOwnerRows()
        let id = ids.mapValues { $0.lowercased() }
        var b = rows
        b.remove(ids["x"]!, at: Self.deletionTime(rows))
        var p = b
        p.drop(ids["r"]!)
        var q = p
        q.drop(ids["u2"]!)
        let convertedP = try Self.convert(p)
        let fileP = convertedP.jsonl
        let fileQ = try Self.convert(q).jsonl
        let fileB = try Self.convert(b).jsonl
        #expect(try Self.line(fileP, "group-t.call")["parentId"]?.stringValue == id["u2"])
        #expect(try Self.blocks(Self.line(fileQ, ids["x"]!), type: "toolCall").count == 2)

        let merged = try ConversationMergeTests.expectAlgebra([fileP, fileQ])
        let tree = ConversationTree(data: merged)
        Self.expectResultsKept(tree, calls: ["call_1", "call_2"], "P and Q")
        #expect(tree.activePath.map(\.id) == [id["u1"]!, id["x"]!, id["u2"]!, "group-t.call"] + ["t1", "t2", "answer", "next"].map { id[$0]! })
        #expect(tree.branchPoints(on: tree.activePath).isEmpty)
        #expect(tree.projection().hollowAssistantIds == [id["x"]!])
        #expect(!tree.displayItems().contains { $0.entry.id == id["x"] })
        try FDConv.export("round5-example3-merged", jsonl: merged, conversationId: convertedP.conversationId, creationMilliseconds: convertedP.creationMilliseconds)

        let all = try ConversationMergeTests.expectAlgebra([fileP, fileQ, fileB])
        let allTree = ConversationTree(data: all)
        Self.expectResultsKept(allTree, calls: ["call_1", "call_2"], "P, Q and B")
        #expect(allTree.activePath.map(\.id) == ["u1", "x", "u2", "r", "t1", "t2", "answer", "next"].map { id[$0]! })
    }

    /// Ato round 5: three devices, A guessing the owner (no u2, no r), B with every row, C with r but not its tool rows.
    /// After merging, in any order and grouping, the active branch is B's and the results stay paired.
    @Test
    func `round 5: three devices, one guessing the owner, one with every row, one missing the tool rows`() throws {
        let (rows, ids) = Self.guessedOwnerRows()
        let id = ids.mapValues { $0.lowercased() }
        var b = rows
        b.remove(ids["x"]!, at: Self.deletionTime(rows))
        var a = b
        a.drop(ids["r"]!)
        a.drop(ids["u2"]!)
        var c = b
        c.drop(ids["t1"]!)
        c.drop(ids["t2"]!)
        let convertedA = try Self.convert(a)
        let merged = try ConversationMergeTests.expectAlgebra([convertedA.jsonl, Self.convert(b).jsonl, Self.convert(c).jsonl])
        let tree = ConversationTree(data: merged)
        Self.expectResultsKept(tree, calls: ["call_1", "call_2"], "A, B and C")
        #expect(tree.activePath.map(\.id) == ["u1", "x", "u2", "r", "t1", "t2", "answer", "next"].map { id[$0]! })
        #expect(tree.branchPoints(on: tree.activePath).isEmpty)
        try FDConv.export("round5-three-devices-merged", jsonl: merged, conversationId: convertedA.conversationId, creationMilliseconds: convertedA.creationMilliseconds)
    }

    /// Ato round 5: the guessing device's tool rows are newer (changed there after the devices stopped syncing), so its
    /// versions of them win and hang under the guessed owner. The owner keeps its calls in the merge, also when the other
    /// device still has x's metadata: the results stay paired, and u2 with r is one fork away.
    @Test
    func `round 5: newer tool rows on the guessing device win under the guessed owner and stay paired`() throws {
        for keepsMetadata in [false, true] {
            let (rows, ids) = Self.guessedOwnerRows()
            let id = ids.mapValues { $0.lowercased() }
            var b = rows
            b.remove(ids["x"]!, at: Self.deletionTime(rows), clearMetadata: !keepsMetadata)
            var a = rows
            a.remove(ids["x"]!, at: Self.deletionTime(rows))
            a.drop(ids["r"]!)
            a.drop(ids["u2"]!)
            for row in ["t1", "t2"] {
                a.update(ids[row]!) { $0.modified = rows.base.addingTimeInterval(500) }
            }
            let label = "B keeps x's metadata \(keepsMetadata)"
            let convertedA = try Self.convert(a)
            let fileB = try Self.convert(b).jsonl
            #expect(try (Self.line(convertedA.jsonl, ids["t1"]!)["fd"]?["rev"]?.int64Value ?? 0) > (Self.line(fileB, ids["t1"]!)["fd"]?["rev"]?.int64Value ?? 0))
            let merged = try ConversationMergeTests.expectAlgebra([convertedA.jsonl, fileB])
            let tree = ConversationTree(data: merged)
            #expect(try Self.line(merged, ids["t1"]!)["parentId"]?.stringValue == id["x"], "A's newer tool row wins (\(label))")
            Self.expectResultsKept(tree, calls: ["call_1", "call_2"], label)
            #expect(tree.activePath.map(\.id) == ["u1", "x", "t1", "t2", "answer", "next"].map { id[$0]! }, "\(label)")
            #expect(tree.branchPoints(on: tree.activePath) == [id["x"]!], "u2 and r are one fork away (\(label))")
            #expect(Array(tree.displayItems(leafId: id["r"]).map(\.entry.id).suffix(2)) == [id["u2"]!, id["r"]!], "\(label)")
            if !keepsMetadata {
                try FDConv.export("round5-newer-tool-rows-merged", jsonl: merged, conversationId: convertedA.conversationId, creationMilliseconds: convertedA.creationMilliseconds)
            }
        }
    }

    /// Review round 5: A has the next question u2 but not the reply r (it writes the stand-in under u2), B has r but not
    /// u2 (r hangs under a1). After merging, in any order, the results hang under r on the active branch, and u2 is on a
    /// branch of its own beside it with only the hollow stand-in below: a fork at a1, and switching to it shows u2.
    @Test
    func `the next question on one device and its reply on another: the question is one fork away`() throws {
        var f = LegacyFactory(title: "Split turn")
        let u1 = f.add("user", "First question.")
        let a1 = f.add("assistant", "A plain answer.", metadata: ["model_id": "cloud-model"])
        let u2 = f.add("user", "Look up two things.")
        let r = f.add("assistant", "Looking them up.", metadata: ["tool_call_group": "GROUP-T", "model_id": "cloud-model"])
        let t1 = Self.toolRow(&f, call: "call_1", index: 0)
        let t2 = Self.toolRow(&f, call: "call_2", index: 1)
        let answer = f.add("assistant", "Here are both.", metadata: ["model_id": "cloud-model"])
        let next = f.add("user", "Thanks.")
        var a = f
        a.drop(r)
        var b = f
        b.drop(u2)
        let convertedA = try Self.convert(a)
        let merged = try ConversationMergeTests.expectAlgebra([convertedA.jsonl, Self.convert(b).jsonl])
        let tree = ConversationTree(data: merged)
        let ids = { (rows: [String]) in rows.map { $0.lowercased() } }
        #expect(tree.activePath.map(\.id) == ids([u1, a1, r, t1, t2, answer, next]))
        Self.expectResultsKept(tree, calls: ["call_1", "call_2"], "split")
        #expect(tree.branchPoints(on: tree.activePath) == ids([a1]), "u2's branch is a fork at a1")
        #expect(tree.children(of: u2.lowercased()).map(\.id) == ["group-t.call"])
        // Review round 6, item 2: what a switch at a1 offers, oldest first, with the leaf to select; nothing at u2, whose
        // only child is the hollow stand-in.
        #expect(tree.branches(at: a1.lowercased()) == [
            ConversationTree.Branch(entryId: u2.lowercased(), leafId: u2.lowercased()),
            ConversationTree.Branch(entryId: r.lowercased(), leafId: next.lowercased()),
        ])
        #expect(tree.branches(at: u2.lowercased()).isEmpty)
        // Switched to: the view shows the question; the stand-in below it is hollow, neither shown nor sent.
        for leaf in [u2.lowercased(), "group-t.call"] {
            #expect(tree.displayItems(leafId: leaf).map(\.entry.id) == ids([u1, a1, u2]))
            #expect(tree.projection(leafId: leaf).messages.compactMap { $0["role"]?.stringValue } == ["user", "assistant", "user"])
        }
        try FDConv.export("split-turn-merged", jsonl: merged, conversationId: convertedA.conversationId, creationMilliseconds: convertedA.creationMilliseconds)
    }

    // MARK: Review Round 6

    /// Ato round 6: a reply r that called two tools (t1, t2), deleted on every device at the same time with its metadata
    /// kept (r still names its group) or cleared (the owner is then found by position), then the answer and a follow-up.
    static func deletedTwoCallReplyRows(clearMetadata: Bool) -> (factory: LegacyFactory, ids: [String: String]) {
        var f = LegacyFactory(title: "Deleted reply with two calls")
        var ids: [String: String] = [:]
        ids["u1"] = f.add("user", "Look up two things.")
        ids["r"] = f.add("assistant", "Looking them up.", metadata: ["tool_call_group": "GROUP-T", "model_id": "cloud-model"])
        ids["t1"] = toolRow(&f, call: "call_1", index: 0)
        ids["t2"] = toolRow(&f, call: "call_2", index: 1)
        ids["answer"] = f.add("assistant", "Here are both.", metadata: ["model_id": "cloud-model"])
        ids["next"] = f.add("user", "Thanks.")
        f.remove(ids["r"]!, at: deletionTime(f), clearMetadata: clearMetadata)
        return (f, ids)
    }

    /// Ato round 6: copies of a deleted reply that each kept the calls their device could rebuild. A has every row and
    /// keeps [call_1, call_2]; B misses t2 and keeps [call_1]; C misses t1 and keeps [call_2]. By bytes B's copy beats A's
    /// (`]` after call_1 sorts above `,`) and so does C's (call_2 above call_1), which left a result of A's without its
    /// call. The copy with more calls wins: merged with A in any order and grouping, the merge is A's file and both
    /// results stay paired, metadata kept or cleared. B and C alone cannot keep both (neither copy has both calls): one
    /// result is left on a branch of its own under the reply, which shows nothing, and the active branch sends the other.
    @Test
    func `round 6: of copies of a deleted reply, the one that kept more calls wins`() throws {
        for clearMetadata in [false, true] {
            let (a, ids) = Self.deletedTwoCallReplyRows(clearMetadata: clearMetadata)
            let id = ids.mapValues { $0.lowercased() }
            var b = a
            b.drop(ids["t2"]!)
            var c = a
            c.drop(ids["t1"]!)
            let label = "metadata \(clearMetadata ? "cleared" : "kept")"
            let convertedA = try Self.convert(a)
            let fileA = convertedA.jsonl
            let fileB = try Self.convert(b).jsonl
            let fileC = try Self.convert(c).jsonl
            let lines = try [fileA, fileB, fileC].map { try Self.line($0, ids["r"]!) }
            #expect(lines.map { Self.blocks($0, type: "toolCall").compactMap { $0["id"]?.stringValue } } == [["call_1", "call_2"], ["call_1"], ["call_2"]], "\(label)")
            #expect(Set(lines.map { $0["fd"]?["rev"] }).count == 1 && Set(lines.map { $0["fd"]?["pts"] }).count == 1, "same deletion, same place (\(label))")
            #expect(lines[0].canonicalData().lexicographicallyPrecedes(lines[1].canonicalData()), "by bytes B's copy would win (\(label))")
            #expect(lines[0].canonicalData().lexicographicallyPrecedes(lines[2].canonicalData()), "by bytes C's copy would win (\(label))")
            for (name, files) in [("A and B", [fileA, fileB]), ("A and C", [fileA, fileC]), ("A, B and C", [fileA, fileB, fileC])] {
                let merged = try ConversationMergeTests.expectAlgebra(files)
                #expect(merged == fileA, "A has every row: the merge is A's file (\(name), \(label))")
                let tree = ConversationTree(data: merged)
                Self.expectResultsKept(tree, calls: ["call_1", "call_2"], "\(name), \(label)")
                #expect(tree.activePath.map(\.id) == ["u1", "r", "t1", "t2", "answer", "next"].map { id[$0]! }, "\(name), \(label)")
                if files.count == 3, !clearMetadata {
                    try FDConv.export("round6-more-calls-win-merged", jsonl: merged, conversationId: convertedA.conversationId, creationMilliseconds: convertedA.creationMilliseconds)
                }
            }
            let partial = try ConversationMergeTests.expectAlgebra([fileB, fileC])
            let partialTree = ConversationTree(data: partial)
            let projection = partialTree.projection()
            let sent = projection.messages.filter { $0["role"]?.stringValue == "toolResult" }.compactMap { $0["toolCallId"]?.stringValue }
            #expect(sent.count == 1 && projection.droppedToolCallIds.isEmpty && projection.droppedToolResultIds.isEmpty, "B and C: sent \(sent) (\(label))")
            Self.expectPaired(projection.messages)
            #expect(FDConv.orphanToolResults(partialTree).count == 1, "B and C: the other result has no call (\(label))")
            #expect(partialTree.branchPoints(on: partialTree.activePath).isEmpty, "B and C: its branch shows nothing (\(label))")
        }
    }

    /// Ato round 6: a group's rev is the latest change of its tool rows, for the real reply and for a stand-in
    /// `<group>.call` alike, so the reply on one device and the stand-in on another (which never got the reply) have the
    /// same rev when their tool rows are the same. The rows then rank by `fd.pts`: the results hang under the real reply
    /// and the stand-in is hollow. Pinned as it is, also with the tool rows changed later on either device: newer rows on
    /// the device with the reply change nothing; newer rows on the stand-in's device win, the results hang under the
    /// stand-in, and the real reply, its calls answered nowhere on its branch, shows its text alone as a branch of its own.
    @Test
    func `round 6: the real reply and a stand-in at the same group rev, and newer tool rows on either device`() throws {
        for newer in ["neither", "the reply's device", "the stand-in's device"] {
            let scenario = LegacyScenarios.toolGroup()
            let ids = scenario.ids
            let id = ids.mapValues { $0.lowercased() }
            var b = scenario.factory
            var a = b
            a.drop(ids["owner"]!)
            let later = b.base.addingTimeInterval(500)
            for row in ["first", "second"] {
                if newer == "the reply's device" { b.update(ids[row]!) { $0.modified = later } }
                if newer == "the stand-in's device" { a.update(ids[row]!) { $0.modified = later } }
            }
            let fileA = try Self.convert(a).jsonl
            let fileB = try Self.convert(b).jsonl
            let standIn = "group-t.call"
            let standInRev = try Self.line(fileA, standIn)["fd"]?["rev"]?.int64Value
            let replyRev = try Self.line(fileB, ids["owner"]!)["fd"]?["rev"]?.int64Value
            if newer == "neither" {
                #expect(standInRev != nil && standInRev == replyRev, "the same group rev")
            }
            let merged = try ConversationMergeTests.expectAlgebra([fileA, fileB])
            let tree = ConversationTree(data: merged)
            let standInWins = newer == "the stand-in's device"
            let holder = standInWins ? standIn : id["owner"]!
            #expect(try Self.line(merged, ids["first"]!)["parentId"]?.stringValue == holder, "\(newer)")
            #expect(tree.activePath.map(\.id) == [id["turn"]!, holder] + ["first", "second", "answer", "next"].map { id[$0]! }, "\(newer)")
            let projection = tree.projection()
            #expect(projection.droppedToolCallIds.isEmpty && projection.droppedToolResultIds.isEmpty && projection.hollowAssistantIds.isEmpty, "\(newer)")
            Self.expectPaired(projection.messages)
            #expect(FDConv.orphanToolResults(tree).isEmpty, "\(newer)")
            if standInWins {
                #expect(tree.branchPoints(on: tree.activePath) == [id["turn"]!], "the real reply's text is a branch of its own")
                #expect(tree.displayItems(leafId: id["owner"]!).map(\.entry.id) == [id["turn"]!, id["owner"]!])
                #expect(tree.projection(leafId: id["owner"]!).droppedToolCallIds == ["call_1", "call_2"])
            } else {
                #expect(tree.branchPoints(on: tree.activePath).isEmpty, "\(newer)")
                #expect(tree.leafId(below: standIn) == nil, "the stand-in is hollow (\(newer))")
            }
        }
    }

    @Test
    func `safety net: a call whose result is erased or missing is neither projected nor displayed`() throws {
        let (factory, ids) = LegacyScenarios.toolGroup()
        let file = try Self.convert(factory).jsonl
        // Erase one result without touching the owner (as a damaged or partial file could have it).
        let damaged = ConversationErasure.erase(ids: [ids["second"]!.lowercased()], rev: Self.ms(factory.base.addingTimeInterval(900)), in: file)
        let tree = ConversationTree(data: damaged)
        let projection = tree.projection()
        #expect(projection.droppedToolCallIds == ["call_2"])
        Self.expectPaired(projection.messages)
        #expect(projection.unpairedMessages.count == projection.messages.count, "messages keep their slots")
        let display = tree.displayItems()
        let owner = try #require(display.first { $0.entry.id == ids["owner"]!.lowercased() })
        guard case let .assistant(message)? = owner.message else {
            Issue.record("owner is not displayed as an assistant")
            return
        }
        #expect(message.content.compactMap { block -> String? in
            if case let .toolCall(call) = block { return call.id }
            return nil
        } == ["call_1"])

        // A result whose call is gone is dropped too.
        let noCall = ConversationErasure.erase(ids: [ids["owner"]!.lowercased()], rev: Self.ms(factory.base.addingTimeInterval(900)), in: file, dropToolCalls: [ids["owner"]!.lowercased()])
        let orphaned = ConversationTree(data: noCall).projection()
        #expect(Set(orphaned.droppedToolResultIds) == ["call_1", "call_2"])
        Self.expectPaired(orphaned.messages)
        #expect(ConversationTree(data: noCall).displayItems().allSatisfy { $0.message?.role != "toolResult" })
    }

    // MARK: Attachment Order

    /// The ids of a message's attachment blocks, in order.
    static func attachmentIds(_ message: JSON?) -> [String] {
        (message?["content"]?.arrayValue ?? []).compactMap { $0["fd"]?["id"]?.stringValue }
    }

    /// Ato 5332: attachments of one message with the same creation time keep today's order, the database's (rowid), not
    /// the order of their ids: in the file, the projection and the view, whatever order the rows are read in.
    @Test
    func `attachments with the same time keep database order, not id order`() throws {
        let (factory, ids) = LegacyScenarios.tiedAttachments()
        let image = try #require(factory.attachments.first { $0.objectId == ids["image"]! })
        let audio = try #require(factory.attachments.first { $0.objectId == ids["audio"]! })
        // The repro: the same time, the image inserted first, its id sorting after the audio's.
        #expect(image.creation == audio.creation && image.rowId < audio.rowId)
        #expect(audio.objectId.utf8.lexicographicallyPrecedes(image.objectId.utf8))

        let expected = [ids["image"]!, ids["audio"]!]
        let question = ids["question"]!.lowercased()
        let converted = try Self.convert(factory)
        #expect(try Self.attachmentIds(Self.line(converted.jsonl, question)["message"]) == expected, "the file")
        let tree = ConversationTree(data: converted.jsonl)
        #expect(Self.attachmentIds(tree.projection().messages.first { $0["role"]?.stringValue == "user" }) == expected, "the projection")
        #expect(Self.attachmentIds(tree.shownEntries(on: tree.activePath).first { $0.entry.id == question }?.message) == expected, "the view")

        // Rows read in another order: the same bytes.
        var reversed = factory.snapshot
        reversed.attachments.reverse()
        #expect(try LegacyConversationConverter.convert(reversed, models: FDConv.models).jsonl == converted.jsonl)

        // Rows without a rowid (the same for both) fall back to the id, whatever their order.
        var noRowIds = reversed
        for index in noRowIds.attachments.indices { noRowIds.attachments[index].rowId = 0 }
        #expect(try Self.attachmentIds(Self.line(LegacyConversationConverter.convert(noRowIds, models: FDConv.models).jsonl, question)["message"]) == [ids["audio"]!, ids["image"]!])
    }

    /// The same rows through a database: the snapshot reads each attachment's rowid, and the file has the order
    /// `attachment(for:)` gives today.
    @Test @MainActor
    func `attachments with the same time from a database: the snapshot reads the rowid, the file has today's order`() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("fdconv-tied-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let seeder = try SQLiteTestSeeder(databaseDir: directory)
        let (factory, ids) = LegacyScenarios.tiedAttachments()
        let conversation = try seeder.conversationMake { $0.update(\.title, to: "Tied Attachments") }
        try ConversationRequestParityTests.insert(factory.snapshot, into: conversation.id, seeder: seeder, keepingAttachmentIds: true)
        try seeder.checkpointAndClose()
        let reader = seeder.makeReader()

        let snapshot = try #require(try reader.legacyConversationSnapshot(identifier: conversation.id))
        let question = try #require(snapshot.messages.first { $0.role == "user" }).objectId
        let today = reader.attachment(for: question).map(\.objectId)
        #expect(today == [ids["image"]!, ids["audio"]!], "today: the image first")
        let image = try #require(snapshot.attachments.first { $0.objectId == ids["image"]! })
        let audio = try #require(snapshot.attachments.first { $0.objectId == ids["audio"]! })
        #expect(image.creation == audio.creation && image.rowId > 0 && image.rowId < audio.rowId, "rowids \(image.rowId), \(audio.rowId)")

        let converted = try LegacyConversationConverter.convert(snapshot, models: reader.legacyModelLookup())
        #expect(try Self.attachmentIds(Self.line(converted.jsonl, question)["message"]) == today, "the file: today's order")
    }

    // MARK: 6.0 Assistant & Tool Image Holder Migration

    @Test
    func `migrating 5.x generated-image holders clears all 8 localized placeholders, preserves real captions, handles orphan holders, and keeps normal user photos`() throws {
        // Every localized single and plural placeholder from Localizable.xcstrings (en, zh-Hans, zh-Hant, ja, ko, de, fr, es).
        let placeholders = [
            "Received an image",
            "收到一张图片",
            "收到一張圖片",
            "画像を受信しました",
            "이미지를 받았습니다",
            "Ein Bild erhalten",
            "Une image reçue",
            "Se recibió una imagen",
            "Received 2 images.",
            "收到 2 张图像。",
            "收到 2 張圖像。",
            "2 枚の画像を受信しました。",
            "이미지 2개를 받았습니다.",
            "2 Bilder empfangen.",
            "2 images reçues.",
            "Se recibieron 2 imágenes.",
        ]
        for placeholder in placeholders {
            #expect(LegacyConversationConverter.isGeneratedImagePlaceholder(placeholder), "should recognize: \(placeholder)")
        }
        #expect(!LegacyConversationConverter.isGeneratedImagePlaceholder("Here is your sunset illustration!"))
        #expect(!LegacyConversationConverter.isGeneratedImagePlaceholder("这张图画了一只橘猫。"))

        var f = LegacyFactory(title: "Localized Generated Images")
        // 1. Normal user-uploaded photo (NOT an attachment_holder) MUST stay on the user message!
        let userPhotoTurn = f.add("user", "Look at my photo.")
        let userPhotoId = f.attach(to: userPhotoTurn, type: "image", name: "my-photo.jpg", image: LegacyFactory.jpeg, preview: LegacyFactory.previewJPEG)

        // 2. Real caption + generated image holder -> caption preserved + image merged onto assistant!
        let captionReply = f.add("assistant", "Here is your cat in watercolor.", metadata: ["model_id": "cloud-model"])
        let captionHolder = f.add("user", "Received an image", metadata: ["attachment_holder": true])
        let captionImgId = f.attach(to: captionHolder, type: "image", name: "Generated Image", image: LegacyFactory.png, preview: LegacyFactory.png)

        // 3. Each localized placeholder + generated image holder(s) -> placeholder cleared + images merged onto assistant!
        var placeholderReplies: [(replyId: String, holderIds: [String], imgIds: [String])] = []
        for (idx, placeholder) in placeholders.enumerated() {
            f.add("user", "Draw #\(idx)")
            let replyId = f.add("assistant", placeholder, metadata: ["model_id": "cloud-model"])
            let holderId = f.add("user", "Received an image", metadata: ["attachment_holder": true])
            let imgId = f.attach(to: holderId, type: "image", name: "Generated Image", image: LegacyFactory.png, preview: LegacyFactory.png)
            placeholderReplies.append((replyId, [holderId], [imgId]))
        }

        // 4. Orphan generated-image holder (preceding assistant was removed) -> standalone PIAssistantMessage (no user bubble, no placeholder text)!
        f.add("user", "Draw an orphan.")
        let deletedReply = f.add("assistant", "Received an image", metadata: ["model_id": "cloud-model"])
        f.remove(deletedReply, at: f.base.addingTimeInterval(900))
        let orphanHolder = f.add("user", "Received an image", metadata: ["attachment_holder": true])
        let orphanImgId = f.attach(to: orphanHolder, type: "image", name: "Generated Image", image: LegacyFactory.png, preview: LegacyFactory.png)

        let converted = try Self.convert(f)
        // Determinism: converting again and converting reversed rows yield identical bytes.
        let reversedSnapshot = LegacyConversationSnapshot(conversation: f.conversation, messages: f.messages.reversed(), attachments: f.attachments.reversed())
        let reversed = try LegacyConversationConverter.convert(reversedSnapshot, models: FDConv.models)
        #expect(converted.jsonl == reversed.jsonl && converted.attachments == reversed.attachments)
        #expect(try ConversationMerge.normalize(converted.jsonl) == converted.jsonl)

        let contents = ConversationFileContents.parse(converted.jsonl)
        let tree = ConversationTree(contents: contents)
        #expect(FDConv.piLastLinePath(tree) == FDConv.livePath(tree))

        // Zero active user attachmentHolder records remain!
        for line in contents.lines where !line.isErased {
            let isUserHolder = line.json["message"]?["role"]?.stringValue == "user" && line.json["message"]?["fd"]?["attachmentHolder"]?.boolValue == true
            #expect(!isUserHolder, "no user attachmentHolder should remain: \(line.id ?? "")")
        }

        // 1. Normal user photo untouched on user record.
        let userLine = try Self.line(converted.jsonl, userPhotoTurn)
        #expect(userLine["message"]?["role"]?.stringValue == "user")
        #expect(Self.blocks(userLine, type: "image").compactMap { $0["fd"]?["id"]?.stringValue } == [userPhotoId])

        // 2. Real caption preserved alongside merged image; holder row folded away.
        #expect(FDConv.entry(converted.jsonl, id: captionHolder.lowercased()) == nil)
        let captionLine = try Self.line(converted.jsonl, captionReply)
        #expect(Self.blocks(captionLine, type: "text").compactMap { $0["text"]?.stringValue } == ["Here is your cat in watercolor."])
        #expect(Self.blocks(captionLine, type: "image").compactMap { $0["fd"]?["id"]?.stringValue } == [captionImgId])

        // 3. All 16 localized placeholders cleared on assistant, images merged, holders folded away.
        for item in placeholderReplies {
            for hId in item.holderIds { #expect(FDConv.entry(converted.jsonl, id: hId.lowercased()) == nil) }
            let replyLine = try Self.line(converted.jsonl, item.replyId)
            #expect(Self.blocks(replyLine, type: "text").isEmpty, "placeholder text must be cleared on \(item.replyId)")
            #expect(Self.blocks(replyLine, type: "image").compactMap { $0["fd"]?["id"]?.stringValue } == item.imgIds)
        }

        // 4. Orphan holder becomes standalone PIAssistantMessage (no user role, no placeholder text).
        let orphanLine = try Self.line(converted.jsonl, orphanHolder)
        #expect(orphanLine["message"]?["role"]?.stringValue == "assistant")
        #expect(Self.blocks(orphanLine, type: "text").isEmpty)
        #expect(Self.blocks(orphanLine, type: "image").compactMap { $0["fd"]?["id"]?.stringValue } == [orphanImgId])

        // Export for fdconv_pi_compat.ts validation.
        try FDConv.export("migrated-generated-images", converted)
    }

    @Test
    func `migrating 5.x grouped and pre-497 ungrouped tool attachment holders folds images into their owning toolResult`() throws {
        var f = LegacyFactory(title: "Migrated Tool Holders")
        f.add("user", "Run both grouped and pre-497 tools.")

        // Grouped tool calls (two tools in GROUP-M, holder right after tool2).
        f.add("assistant", "Running tools.", metadata: ["model_id": "cloud-model", "tool_call_group": "GROUP-M"])
        let t1 = f.add("toolHint", metadata: [
            "tool_request": FDConv.toolRequest(id: "call_g1", name: "list_files", args: "{}"),
            "tool_call_group": "GROUP-M", "tool_call_index": 0, "model_output": "a.png",
        ], toolStatus: .init(name: "list_files", state: 1, message: "ok"))
        let t2 = f.add("toolHint", metadata: [
            "tool_request": FDConv.toolRequest(id: "call_g2", name: "read_image", args: #"{"path":"a.png"}"#),
            "tool_call_group": "GROUP-M", "tool_call_index": 1, "model_output": "Collected 1 attachments from tool read_image.",
        ], toolStatus: .init(name: "read_image", state: 1, message: "Collected 1 attachments"))
        let groupedHolder = f.add("user", "Collected 1 attachments from tool read_image.", metadata: [
            "attachment_holder": true, "tool_call_group": "GROUP-M",
        ])
        let groupedImgId = f.attach(to: groupedHolder, type: "image", name: "Tool Provided Image", image: LegacyFactory.png, preview: LegacyFactory.png)

        // Pre-#497 ungrouped tool call + ungrouped holder right after it.
        let oldTool = f.add("toolHint", metadata: [
            "tool_request": FDConv.toolRequest(id: "call_old", name: "flowdown_script", args: #"{"script":"readImage()"}"#),
        ], toolStatus: .init(name: "Script", state: 1, message: "Collected 1 attachments from tool Script."))
        let oldHolder = f.add("user", "Collected 1 attachments from tool Script.", metadata: ["attachment_holder": true])
        let oldImgId = f.attach(to: oldHolder, type: "image", name: "Tool Provided Image", image: LegacyFactory.jpeg, preview: LegacyFactory.previewJPEG)

        f.add("assistant", "Done.", metadata: ["model_id": "cloud-model"])

        let converted = try Self.convert(f)
        #expect(FDConv.entry(converted.jsonl, id: groupedHolder.lowercased()) == nil)
        #expect(FDConv.entry(converted.jsonl, id: oldHolder.lowercased()) == nil)

        // Grouped holder folded into closest preceding toolResult (`t2`), not `t1`.
        let t1Line = try Self.line(converted.jsonl, t1)
        let t2Line = try Self.line(converted.jsonl, t2)
        #expect(Self.blocks(t1Line, type: "image").isEmpty)
        #expect(Self.blocks(t2Line, type: "image").compactMap { $0["fd"]?["id"]?.stringValue } == [groupedImgId])

        // Pre-#497 ungrouped holder folded into `oldTool`.
        let oldLine = try Self.line(converted.jsonl, oldTool)
        #expect(Self.blocks(oldLine, type: "image").compactMap { $0["fd"]?["id"]?.stringValue } == [oldImgId])

        // Display rows attach images to the toolHint rows with zero user holder rows.
        let tree = ConversationTree(data: converted.jsonl)
        let display = FDConvDisplayRows.rows(of: tree, conversationId: f.conversationId, attachmentData: { converted.attachments[$0] })
        #expect(display.messages.filter { $0.role == .user }.count == 1)
        #expect(display.attachments[t2.lowercased()]?.map(\.objectId) == [groupedImgId])
        #expect(display.attachments[oldTool.lowercased()]?.map(\.objectId) == [oldImgId])
        #expect(FDConv.piLastLinePath(tree) == FDConv.livePath(tree))

        // Export for fdconv_pi_compat.ts validation.
        try FDConv.export("migrated-tool-images", converted)
    }
}
