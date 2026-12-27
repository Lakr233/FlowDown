@testable import ChatClientKit
@preconcurrency @testable import FlowDown
import Foundation
import KWWKAgent
import KWWKAI
@testable import Storage
import Testing
import UIKit

/// Images a model generates and images a tool returns, on the 6.0 path:
/// - Generated images are stored natively as `PIImageContent` blocks inside `PIAssistantMessage.content` (never a
///   separate right-side user `"Received an image"` holder row and never `"Received N images."` placeholder text).
/// - Tool-returned images are stored natively inside `PIToolResultMessage.content` and attached to the `toolHint` row.
/// - Request projection strips `.image` from `.assistant`, omits empty assistant turns (including thinking-only+image
///   when `!preservesThinking`), and appends transient wire-only `user([image_url])` carriers after the reply (or after
///   its tool results) for `.visual` models only; non-`.visual` models receive zero image bytes and zero placeholder text.
@Suite(.serialized, .globalAppState)
struct FDConvGeneratedImageTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    typealias S = FDConvSessionTests
    typealias Script = FDConvSessionTests.Script

    // MARK: Helpers

    static func png(_ seed: Int) -> Data { FDSeedScriptedServer.makePNG(width: 24, height: 16, seed: seed) }

    /// The bytes FlowDown keeps for a generated image (`ImageAttachmentProcessor.sendablePayload`).
    static func stored(_ seed: Int) -> Data { ImageAttachmentProcessor.sendablePayload(for: png(seed))?.data ?? png(seed) }

    /// OpenRouter's `delta.images` entry for an image.
    static func image(_ data: Data) -> [String: Any] {
        ["type": "image_url", "image_url": ["url": "data:image/png;base64," + data.base64EncodedString()]]
    }

    static func image(_ seed: Int) -> [String: Any] { image(png(seed)) }

    static let notAnImage = image(Data("not an image".utf8))

    /// Any legacy user attachment-holder records on the active branch (must always be empty on 6.0).
    static func userHolders(_ tree: ConversationTree) -> [PIUserMessage] {
        S.entries(tree) { _ in true }.compactMap { entry -> PIUserMessage? in
            guard case let .message(.user(user)) = entry.body, user.fd?.attachmentHolder == true else { return nil }
            return user
        }
    }

    /// Native `PIImageContent` blocks inside active assistant records.
    static func assistantImageBlocks(_ tree: ConversationTree) -> [PIImageContent] {
        S.replies(tree).flatMap { reply in
            reply.content.compactMap { if case let .image(image) = $0 { image } else { nil } }
        }
    }

    /// Native `PIImageContent` blocks inside active toolResult records.
    static func toolResultImageBlocks(_ tree: ConversationTree) -> [PIImageContent] {
        S.entries(tree) { _ in true }.flatMap { entry -> [PIImageContent] in
            guard case let .message(.toolResult(result)) = entry.body else { return [] }
            return result.content.compactMap { if case let .image(image) = $0 { image } else { nil } }
        }
    }

    /// The attachments currently shown on assistant rows: their names and bytes.
    @MainActor
    static func shownAssistantImages(_ h: S.Harness) -> [(name: String, bytes: Data)] {
        h.session.messages.filter { $0.role == .assistant }.flatMap { row in
            h.session.attachments(for: row.objectId).map { ($0.name, $0.imageRepresentation) }
        }
    }

    /// The attachments currently shown on tool rows: their names and bytes.
    @MainActor
    static func shownToolImages(_ h: S.Harness) -> [(name: String, bytes: Data)] {
        h.session.messages.filter { $0.role == .toolHint || $0.role == .webSearch }.flatMap { row in
            h.session.attachments(for: row.objectId).map { ($0.name, $0.imageRepresentation) }
        }
    }

    /// The messages of a request body after `count` messages, each as its role and its text or "[image <url prefix>]".
    static func messages(_ body: Data, after count: Int = 0) -> [String] {
        KWWKBridgeTests.messages(body).dropFirst(count).map { message in
            let role = message["role"] as? String ?? "?"
            let calls = (message["tool_calls"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
            let suffix = calls.isEmpty ? "" : " calls \(calls.joined(separator: ","))"
            if let text = message["content"] as? String { return "\(role) \(text)" + suffix }
            let parts = (message["content"] as? [[String: Any]] ?? []).map { part -> String in
                if let url = (part["image_url"] as? [String: Any])?["url"] as? String { return "[image \(url.prefix(22))]" }
                return part["text"] as? String ?? "?"
            }
            return "\(role) \(parts.joined(separator: " "))" + suffix
        }
    }

    static func imageURLs(_ body: Data) -> [String] { (try? WireJSON.imageURLs(in: body)) ?? [] }

    static func dataURL(_ data: Data) -> String { "data:image/png;base64," + data.base64EncodedString() }

    // MARK: With Text

    /// Some servers send the image without `;base64` in its URL, or its base64 alone (yellowplushq/kwwk#399).
    @Test(arguments: ["data:image/png,", ""]) @MainActor
    func `an image sent without its base64 mark is kept`(prefix: String) async throws {
        let image: [String: Any] = ["type": "image_url", "image_url": ["url": prefix + Self.png(3).base64EncodedString()]]
        let chunks = [Script.chunk(["role": "assistant", "content": "Here is a cat."]), Script.chunk(["images": [image]]), Script.chunk([:], finish: "stop"), Script.done]
        try await S.run(script: Script([.stream(chunks)])) { h in
            let finished = h.send("Draw a cat.")
            try await ConvTest.waitUntil(timeout: .seconds(30)) { finished.value }
            #expect(h.records == ["user Draw a cat.", "assistant stop Here is a cat. +1 image"], "\(h.records)")
            #expect(Self.shownAssistantImages(h).map(\.bytes) == [Self.stored(3)])
        }
    }

    /// OpenRouter's `delta.images` with text (and an invalid payload, skipped): the image attaches live onto the
    /// assistant row itself (zero user holder row, zero `"Received an image"` text), the draft stores the image block
    /// inside `draft.reply.content` (`holders == nil`), the written `PIAssistantMessage` contains the text + image
    /// block, reopening restores the same row and attachment, and the next request carries the transient visual
    /// `user([image_url])` carrier while continuing the previous request byte for byte.
    @Test @MainActor
    func `an image with text: attached live to the assistant row, stored in PIAssistantMessage, sent as transient visual carrier`() async throws {
        let first = [Script.chunk(["role": "assistant", "content": "Here is a cat."]), Script.chunk(["images": [Self.image(1), Self.notAnImage]])]
        let script = Script([.held(first, then: [Script.chunk([:], finish: "stop"), Script.done]), .stream(Script.text("You are welcome."))])
        try await S.run(script: script) { h in
            let finished = h.send("Draw a cat.")
            try await ConvTest.waitUntil(timeout: .seconds(30)) { !Self.shownAssistantImages(h).isEmpty }
            // Live: attached directly to the assistant row; zero user holder rows; nothing written to jsonl yet.
            #expect(h.rows == ["user Draw a cat.", "assistant Here is a cat."], "\(h.rows)")
            #expect(Self.shownAssistantImages(h).map { $0.name } == ["Generated Image"] && Self.shownAssistantImages(h).map { $0.bytes } == [Self.stored(1)])
            #expect(Self.userHolders(h.store.tree).isEmpty)
            let draft = try #require(h.store.readReplyDraft())
            #expect(draft.holders == nil, "6.0 drafts never write user holder records")
            let draftImages = draft.reply.content.compactMap { if case let .image(img) = $0 { img } else { nil } }
            #expect(draftImages.count == 1 && draftImages.first?.fd?.name == "Generated Image")
            let replyRow = try #require(h.session.messages.last)
            h.script.release()
            try await ConvTest.waitUntil(timeout: .seconds(30)) { finished.value }
            #expect(!FileManager.default.fileExists(atPath: h.store.replyDraftURL.path))

            #expect(h.records == ["user Draw a cat.", "assistant stop Here is a cat. +1 image"], "\(h.records)")
            #expect(Self.userHolders(h.store.tree).isEmpty)
            let block = try #require(Self.assistantImageBlocks(h.store.tree).first)
            let stored = Self.stored(1)
            let file = ConversationAttachmentFile.fileName(for: stored, type: ConversationAttachmentFile.detectType(stored))
            let attachment = try #require(h.session.attachments(for: replyRow.objectId).first)
            #expect(block.data.isEmpty && block.mimeType == "image/png")
            #expect(block.fd == BlockFD(
                file: file, preview: file, name: "Generated Image", bytes: Int64(stored.count), description: nil, id: attachment.id,
                storageSuffix: attachment.storageSuffix,
            ), "\(String(describing: block.fd))")
            #expect(UUID(uuidString: attachment.id) != nil && UUID(uuidString: attachment.storageSuffix) != nil)
            #expect(h.store.attachmentData(file) == stored)

            let rows = h.rows
            await h.reopen()
            #expect(h.rows == rows, "\(h.rows)")
            #expect(Self.shownAssistantImages(h).map { $0.name } == ["Generated Image"] && Self.shownAssistantImages(h).map { $0.bytes } == [stored])

            try await h.sendAndWait("Thanks.")
            let bodies = h.script.bodies
            try #require(bodies.count == 2)
            #expect(try WireJSON.continues(bodies[0], into: bodies[1]), "the next request starts with the one before")
            let head = KWWKBridgeTests.messages(bodies[0]).count
            #expect(Self.messages(bodies[1], after: head) == [
                "assistant Here is a cat.", "user [image data:image/png;base64,]", "user Thanks.",
            ], "\(Self.messages(bodies[1], after: head))")
            #expect(Self.imageURLs(bodies[1]) == [Self.dataURL(stored)])
            let bodyText = String(decoding: bodies[1], as: UTF8.self)
            #expect(!bodyText.contains("image omitted") && !bodyText.contains("Received an image"))
            #expect(h.databaseRows.messages == 0 && h.databaseRows.attachments == 0)

            // Export native generated-image package + projection dump for fdconv_pi_compat.ts.
            let exportRoot = FDConv.outputDirectory("assistant-images")
            let target = exportRoot.appendingPathComponent("generated-with-text", isDirectory: true).appendingPathComponent(h.store.packageURL.lastPathComponent, isDirectory: true)
            try? FileManager.default.removeItem(at: target)
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: h.store.packageURL, to: target)
            try FDConv.writeProjectionDump(ConversationTree(data: Data(contentsOf: h.store.jsonlURL)), packageURL: target)
        }
    }

    // MARK: Without Text, Several

    /// Two images and no text: stored natively in one image-only `PIAssistantMessage` (empty document, zero
    /// `"Received 2 images."` placeholder, zero user holder rows). A `.visual` model receives only the two transient
    /// `user([image_url])` carriers (empty assistant omitted); a non-`.visual` model receives zero image bytes and
    /// zero placeholder text.
    @Test(arguments: [(#"{"modalities":["image","text"]}"#, true), ("", true), ("", false)]) @MainActor
    func `two images without text: image-only assistant row, zero placeholder text, transient visual carriers only`(bodyFields: String, visual: Bool) async throws {
        let painted = [
            Script.chunk(["role": "assistant", "content": ""]), Script.chunk(["images": [Self.image(2)]]), Script.chunk(["images": [Self.image(3)]]),
            Script.chunk([:], finish: "stop"), Script.done,
        ]
        let capabilities: Set<ModelCapabilities> = visual ? [.tool, .visual] : [.tool]
        try await S.run(capabilities: capabilities, bodyFields: bodyFields, script: Script([.stream(painted)])) { h in
            try await h.sendAndWait("Draw two.")
            let expected = ["user Draw two.", "assistant "]
            #expect(h.rows == expected, "\(h.rows)")
            #expect(h.records == ["user Draw two.", "assistant stop  +2 image"], "\(h.records)")
            #expect(Self.userHolders(h.store.tree).isEmpty)
            #expect(Self.shownAssistantImages(h).map { $0.name } == ["Generated Image", "Generated Image #2"])
            #expect(Self.shownAssistantImages(h).map { $0.bytes } == [Self.stored(2), Self.stored(3)])
            #expect(Self.assistantImageBlocks(h.store.tree).map(\.fd?.name) == ["Generated Image", "Generated Image #2"])
            await h.reopen()
            #expect(h.rows == expected, "\(h.rows)")
            #expect(Self.shownAssistantImages(h).map { $0.name } == ["Generated Image", "Generated Image #2"])

            try await h.sendAndWait("Nice.")
            let body = try #require(h.script.bodies.last)
            let head = KWWKBridgeTests.messages(try #require(h.script.bodies.first)).count
            let image = "user [image data:image/png;base64,]"
            let expectedAfter = (visual ? [image, image] : []) + ["user Nice."]
            #expect(Self.messages(body, after: head) == expectedAfter, "\(Self.messages(body, after: head))")
            #expect(Self.imageURLs(body) == (visual ? [Self.dataURL(Self.stored(2)), Self.dataURL(Self.stored(3))] : []))
            let bodyText = String(decoding: body, as: UTF8.self)
            #expect(!bodyText.contains("Received an image") && !bodyText.contains("Received 2 images"))
        }
    }

    // MARK: With A Tool Call

    /// An image in a reply that also calls a tool: the image block sits inside the assistant record before its
    /// `toolCall`, attached to that assistant row (never a user holder row). The follow-up sends the transient visual
    /// carrier after the tool result; the next turn after reopen continues the follow-up byte for byte.
    @Test @MainActor
    func `an image with a tool call: attached to the assistant row, transient carrier after the tool result, next turn continues`() async throws {
        let lookup = PromptCacheTools.StubTool("lookup", strict: false) { _ in .init(text: "Cats are soft.") }
        let call: [String: Any] = ["index": 0, "id": "call_1", "type": "function", "function": ["name": "lookup", "arguments": #"{"query":"cats"}"#]]
        let painted = [
            Script.chunk(["role": "assistant", "content": "Drawing it, then looking it up."]), Script.chunk(["images": [Self.image(4)]]),
            Script.chunk(["tool_calls": [call]]), Script.chunk([:], finish: "tool_calls"), Script.done,
        ]
        let script = Script([.stream(painted), .stream(Script.text("Cats are soft, says the lookup.")), .stream(Script.text("Bye."))])
        try await S.run(tools: [lookup], script: script) { h in
            try await h.sendAndWait("Draw a cat and look cats up.", tools: true)
            #expect(h.records == [
                "user Draw a cat and look cats up.", "system", "assistant toolUse Drawing it, then looking it up. +1 image calls call_1",
                "toolResult call_1 Cats are soft.", "assistant stop Cats are soft, says the lookup.",
            ], "\(h.records)")
            #expect(Self.userHolders(h.store.tree).isEmpty)
            let rows = h.rows
            #expect(rows.filter { !$0.hasPrefix("toolHint") } == [
                "user Draw a cat and look cats up.", "assistant Drawing it, then looking it up.", "assistant Cats are soft, says the lookup.",
            ], "\(rows)")
            #expect(Self.shownAssistantImages(h).map(\.bytes) == [Self.stored(4)])

            let bodies = h.script.bodies
            try #require(bodies.count == 2)
            let head = KWWKBridgeTests.messages(bodies[0]).count
            let image = "user [image data:image/png;base64,]"
            #expect(Self.messages(bodies[1], after: head) == ["assistant Drawing it, then looking it up. calls call_1", "tool Cats are soft.", image],
                    "\(Self.messages(bodies[1], after: head))")

            await h.reopen()
            #expect(h.rows == rows, "\(h.rows)")
            #expect(Self.shownAssistantImages(h).map(\.bytes) == [Self.stored(4)])
            try await h.sendAndWait("Thanks.", tools: true)
            let next = try #require(h.script.bodies.last)
            #expect(try WireJSON.continues(bodies[1], into: next), "the next turn starts with the follow-up's request")
            #expect(Self.messages(next, after: KWWKBridgeTests.messages(bodies[1]).count) == ["assistant Cats are soft, says the lookup.", "user Thanks."])
            #expect(Self.imageURLs(next) == [Self.dataURL(Self.stored(4))])
        }
    }

    // MARK: A Model That Does Not See Images (Ato 5706, Item 1)

    /// A model without `.visual`: the generated image is still saved natively on the assistant record and shown to the
    /// user, while the follow-up and next turn send ZERO image bytes and ZERO placeholder text (still byte-continuing
    /// across reopen).
    @Test @MainActor
    func `an image with a tool call to a model without vision: image saved natively, follow-up and next turn send zero image bytes and zero placeholder`() async throws {
        let lookup = PromptCacheTools.StubTool("lookup", strict: false) { _ in .init(text: "Cats are soft.") }
        let call: [String: Any] = ["index": 0, "id": "call_1", "type": "function", "function": ["name": "lookup", "arguments": #"{"query":"cats"}"#]]
        let painted = [
            Script.chunk(["role": "assistant", "content": "Drawing it, then looking it up."]), Script.chunk(["images": [Self.image(12)]]),
            Script.chunk(["tool_calls": [call]]), Script.chunk([:], finish: "tool_calls"), Script.done,
        ]
        let script = Script([.stream(painted), .stream(Script.text("Cats are soft, says the lookup.")), .stream(Script.text("Bye."))])
        try await S.run(tools: [lookup], capabilities: [.tool], script: script) { h in
            try await h.sendAndWait("Draw a cat and look cats up.", tools: true)
            #expect(h.records == [
                "user Draw a cat and look cats up.", "system", "assistant toolUse Drawing it, then looking it up. +1 image calls call_1",
                "toolResult call_1 Cats are soft.", "assistant stop Cats are soft, says the lookup.",
            ], "\(h.records)")
            #expect(Self.shownAssistantImages(h).map(\.bytes) == [Self.stored(12)], "the image is kept")

            let bodies = h.script.bodies
            try #require(bodies.count == 2)
            let head = KWWKBridgeTests.messages(bodies[0]).count
            #expect(Self.messages(bodies[1], after: head) == ["assistant Drawing it, then looking it up. calls call_1", "tool Cats are soft."],
                    "\(Self.messages(bodies[1], after: head))")
            #expect(Self.imageURLs(bodies[1]).isEmpty)
            let followUp = String(decoding: bodies[1], as: UTF8.self)
            #expect(!followUp.contains("image_url") && !followUp.contains("image omitted") && !followUp.contains("Received an image"))

            let rows = h.rows
            await h.reopen()
            #expect(h.rows == rows, "\(h.rows)")
            try await h.sendAndWait("Thanks.", tools: true)
            let next = try #require(h.script.bodies.last)
            #expect(try WireJSON.continues(bodies[1], into: next), "the next turn, built from the file, starts with the follow-up's request")
            #expect(Self.messages(next, after: KWWKBridgeTests.messages(bodies[1]).count) == ["assistant Cats are soft, says the lookup.", "user Thanks."])
            #expect(Self.imageURLs(next).isEmpty)
        }
    }

    // MARK: Counted When Compacting (Ato 5706, Item 2)

    /// Near the context length, the follow-up after a reply that generated images and called a tool counts the
    /// transient image carriers (512 tokens each) for `.visual` models only, triggering auto-compaction for `.visual`
    /// while leaving non-`.visual` models untouched.
    @Test(arguments: [true, false]) @MainActor
    func `near the context length, a follow-up's generated images are counted, for a model that sees them only`(visual: Bool) async throws {
        typealias P = FDConvPromptCacheTests
        let lookup = PromptCacheTools.StubTool("lookup", strict: false) { _ in .init(text: "Cats are soft.") }
        let call: [String: Any] = ["index": 0, "id": "call_1", "type": "function", "function": ["name": "lookup", "arguments": #"{"query":"cats"}"#]]
        let painted = [
            Script.chunk(["role": "assistant", "content": "Drawing four, then looking it up."]), Script.chunk(["images": [13, 14, 15, 16].map { Self.image($0) }]),
            Script.chunk(["tool_calls": [call]]), Script.chunk([:], finish: "tool_calls"), Script.done,
        ]
        let script = Script(
            [
                .stream(Script.text(P.long("Answer A"))), .stream(painted), .stream(Script.text("Cats are soft, says the lookup.")),
                .stream(Script.text("You are welcome.")),
            ],
            defaultCompactionReply: .stream(Script.text("Summary of Topic A.")),
        )
        try await S.run(tools: [lookup], capabilities: visual ? [.tool, .visual] : [.tool], context: .short_4k, script: script) { h in
            try await h.sendAndWait(P.long("Topic A"), tools: true)
            try await h.sendAndWait("Draw four cats and look cats up.", tools: true)
            let live = P.liveBodies(h)
            try #require(live.count == 3, "\(h.rows)")
            #expect(visual ? !P.compactionBodies(h).isEmpty : P.compactionBodies(h).isEmpty)
            #expect(S.entries(h.store.tree) { $0.isFlowDownCompaction }.count == (visual ? 1 : 0))
            let earlier = ["Topic A\\nword", "Answer A\\nword"]
            let first = String(decoding: live[1], as: UTF8.self)
            #expect(earlier.allSatisfy { first.contains($0) } && P.compactionRecap(live[1]) == nil, "the first request of the turn fits")

            let followUp = String(decoding: live[2], as: UTF8.self)
            let image = "user [image data:image/png;base64,]"
            let carriers = visual ? Array(repeating: image, count: 4) : []
            let tail = ["assistant Drawing four, then looking it up. calls call_1", "tool Cats are soft."] + carriers
            #expect(Array(Self.messages(live[2]).suffix(tail.count)) == tail, "\(Self.messages(live[2]))")
            #expect(Self.imageURLs(live[2]) == (visual ? [13, 14, 15, 16].map { Self.dataURL(Self.stored($0)) } : []))
            #expect(!followUp.contains("Received an image"))
            if visual {
                #expect(!earlier.contains { followUp.contains($0) }, "the earlier turn is compacted away")
                #expect(P.compactionRecap(live[2])?.contains("Summary of Topic A.") == true, "\(String(describing: P.compactionRecap(live[2])))")
                #expect(P.compactions(h) == [P.compacted] && P.hints(h).isEmpty, "\(h.rows)")
            } else {
                #expect(earlier.allSatisfy { followUp.contains($0) } && P.compactionRecap(live[2]) == nil, "nothing is compacted")
                #expect(P.compactions(h).isEmpty && P.hints(h).isEmpty, "\(h.rows)")
            }

            try await h.sendAndWait("Thanks.", tools: true)
            #expect(try WireJSON.continues(live[2], into: #require(P.liveBodies(h).last)), "the next turn starts with the follow-up's request")
            #expect(P.compactions(h) == (visual ? [P.compacted] : []) && P.hints(h).isEmpty, "\(h.rows)")
            for body in P.liveBodies(h) { #expect(FDConvReviewTests.wireProblems(body).isEmpty, "\(FDConvReviewTests.wireProblems(body))") }
        }
    }

    /// `KWWKContextPolicy.estimateTokens` + `KWWKContextCompactor`: counts the transient image carrier (512 tokens)
    /// for `.visual` models, adds 0 tokens for non-`.visual` models, and enforces the 100% hard overflow error when
    /// an irreducible visual follow-up exceeds the context limit.
    @Test
    func `context estimation counts transient carriers as 512 tokens for visual and 0 for non-visual, enforcing overflow on irreducible visual follow-ups`() async throws {
        let image = KWWKAI.ImageContent(data: Self.png(17).base64EncodedString(), mimeType: "image/png")
        let call = KWWKAI.ToolCall(id: "call_1", name: "lookup", arguments: .object(["query": .string("cats")]))
        func assistant(_ content: [KWWKAI.AssistantBlock], _ stopReason: KWWKAI.StopReason, _ timestamp: Int64) -> KWWKAI.Message {
            .assistant(KWWKAI.AssistantMessage(content: content, api: "openai-completions", provider: "openai", model: "gpt-4.1", stopReason: stopReason, timestamp: timestamp))
        }
        let turn: [KWWKAI.Message] = [
            .user(KWWKAI.UserMessage(text: "Draw a cat and look cats up.", timestamp: 3)),
            assistant([.text(KWWKAI.TextContent(text: "Drawing it.")), .image(image), .toolCall(call)], .toolUse, 4),
            .toolResult(KWWKAI.ToolResultMessage(toolCallId: "call_1", toolName: "lookup", content: [.text(KWWKAI.TextContent(text: "Cats are soft."))], timestamp: 5)),
        ]
        func estimate(_ messages: [KWWKAI.Message]) async -> Int {
            await Task.detached {
                KWWKContextPolicy.estimateTokens(messages: messages, systemParts: ["You are FlowDown."], tools: [], placement: .finalUserMessage, preservesThinking: false)
            }.value
        }

        let seeing = await KWWKRequestPasses.replacingGeneratedImages(turn, capabilities: [.tool, .visual])
        let blind = await KWWKRequestPasses.replacingGeneratedImages(turn, capabilities: [.tool])
        let withImage = await estimate(seeing)
        let withoutImage = await estimate(blind)
        let raw = await estimate(turn)
        #expect(withImage - withoutImage >= 512, "transient image carrier counts 512 tokens: \(withImage) vs \(withoutImage)")
        #expect(withoutImage == raw, "non-visual adds zero placeholder tokens: \(withoutImage) vs \(raw)")

        let limit = withImage - 1
        func compactor(_ capabilities: Set<ModelCapabilities>) -> KWWKContextCompactor {
            let model = KWWKModelFactory.model(.init(identifier: "gpt-4.1", endpoint: KWWKParity.endpoint, capabilities: capabilities, contextWindow: limit))
            let output = KWWKProjectionBridge.Output(systemPrompt: "You are FlowDown.", systemParts: ["You are FlowDown."], messages: turn, entryIDs: [nil, nil, nil], losses: [])
            let snapshot = KWWKContextCompactor.ProjectionSnapshot(
                output: output, path: [],
                rawProjection: ConversationTree(contents: ConversationFileContents(header: nil, lines: [])).projection(),
            )
            return KWWKContextCompactor(
                model: model, modelID: "test-model", contextLimit: limit, capabilities: capabilities, placement: .finalUserMessage,
                tools: [], summaryReasoning: nil,
                compactionStreamFn: { _, _, _ in throw KWWKContextPolicy.overflowError },
                initialOutput: output,
                setCompactingActivity: { _ in },
                currentProjection: { snapshot },
                persistCompaction: { _ in },
            )
        }

        let plain = compactor([.tool])
        let plainSent = await plain.transformContext(turn, cancellation: nil)
        #expect(plainSent == blind)
        let plainRequest = plain.takeRequest()
        #expect(!plainRequest.overflow && !plainRequest.cancelled && plainRequest.followsToolCalls)

        let visualCompactor = compactor([.tool, .visual])
        _ = await visualCompactor.transformContext(turn, cancellation: nil)
        let visualRequest = visualCompactor.takeRequest()
        #expect(visualRequest.overflow && !visualRequest.cancelled && visualRequest.followsToolCalls, "an irreducible visual follow-up over 100% must fail with overflow")
    }

    /// `RequestState.followsToolCalls` is read before transient carriers are appended after tool results.
    @Test
    func `a follow-up after a reply that generated an image still answers tool calls`() async throws {
        let image = KWWKAI.ImageContent(data: Self.png(18).base64EncodedString(), mimeType: "image/png")
        let call = KWWKAI.ToolCall(id: "call_1", name: "lookup", arguments: .object(["query": .string("cats")]))
        func assistant(_ content: [KWWKAI.AssistantBlock], _ timestamp: Int64) -> KWWKAI.Message {
            .assistant(KWWKAI.AssistantMessage(content: content, api: "openai-completions", provider: "openai", model: "gpt-4.1", stopReason: .toolUse, timestamp: timestamp))
        }
        let user = KWWKAI.Message.user(KWWKAI.UserMessage(text: "Draw a cat and look cats up.", timestamp: 1))
        let result = KWWKAI.Message.toolResult(KWWKAI.ToolResultMessage(
            toolCallId: "call_1", toolName: "lookup", content: [.text(KWWKAI.TextContent(text: "Cats are soft."))], timestamp: 3,
        ))
        let withImage = [user, assistant([.text(KWWKAI.TextContent(text: "Drawing it.")), .image(image), .toolCall(call)], 2), result]
        let withoutImage = [user, assistant([.text(KWWKAI.TextContent(text: "Drawing it.")), .toolCall(call)], 2), result]
        func compactor(_ capabilities: Set<ModelCapabilities>) -> KWWKContextCompactor {
            let model = KWWKModelFactory.model(.init(identifier: "gpt-4.1", endpoint: KWWKParity.endpoint, capabilities: capabilities, contextWindow: 128_000))
            let output = KWWKProjectionBridge.Output(systemPrompt: "You are FlowDown.", systemParts: ["You are FlowDown."], messages: [], entryIDs: [], losses: [])
            let snapshot = KWWKContextCompactor.ProjectionSnapshot(
                output: output, path: [],
                rawProjection: ConversationTree(contents: ConversationFileContents(header: nil, lines: [])).projection(),
            )
            return KWWKContextCompactor(
                model: model, modelID: "test-model", contextLimit: 128_000, capabilities: capabilities, placement: .finalUserMessage,
                tools: [], summaryReasoning: nil,
                compactionStreamFn: { _, _, _ in throw KWWKContextPolicy.overflowError },
                initialOutput: output,
                setCompactingActivity: { _ in },
                currentProjection: { snapshot },
                persistCompaction: { _ in },
            )
        }

        for capabilities: Set<ModelCapabilities> in [[.tool, .visual], [.tool]] {
            let carrierCount = capabilities.contains(.visual) ? 1 : 0
            for (messages, carriers) in [(withImage, carrierCount), (withoutImage, 0)] {
                let follows = compactor(capabilities)
                let sent = await follows.transformContext(messages, cancellation: nil)
                #expect(sent.count == messages.count + carriers, "\(capabilities): \(sent.count)")
                if carriers > 0 {
                    #expect(!KWWKContextPolicy.followsToolCalls(sent), "sent transcript ends with transient visual carrier")
                }
                #expect(follows.takeRequest().followsToolCalls, "\(capabilities), \(carriers) carriers: follows tool calls")
                #expect(follows.takeRequest().followsToolCalls, "kwwk asking again keeps it")
            }
            let first = compactor(capabilities)
            _ = await first.transformContext([user], cancellation: nil)
            #expect(!first.takeRequest().followsToolCalls, "the turn's first request resends the turn on a Retry")
        }
    }

    /// Session-level Retry test: retrying after an image turn picks the same prompt-cache hints as without images (none).
    @Test(arguments: [true, false]) @MainActor
    func `a retry after an image turn picks the same prompt cache hint as without images`(visual: Bool) async throws {
        let capabilities: Set<ModelCapabilities> = visual ? [.tool, .visual] : [.tool]
        let lookup = PromptCacheTools.StubTool("lookup", strict: false) { _ in .init(text: "Cats are soft.") }
        let call: [String: Any] = ["index": 0, "id": "call_1", "type": "function", "function": ["name": "lookup", "arguments": #"{"query":"cats"}"#]]

        func turnWithTool(imageSeed: Int?) -> [String] {
            var chunks = [Script.chunk(["role": "assistant", "content": "Looking it up."])]
            if let imageSeed { chunks.append(Script.chunk(["images": [Self.image(imageSeed)]])) }
            chunks += [Script.chunk(["tool_calls": [call]]), Script.chunk([:], finish: "tool_calls"), Script.done]
            return chunks
        }

        func runRetry(withImages: Bool) async throws -> (hints: [String], followUp: Data) {
            let script = Script([
                .stream(turnWithTool(imageSeed: withImages ? 19 : nil)),
                .stream(Script.text("Initial answer.")),
                .stream(turnWithTool(imageSeed: withImages ? 20 : nil)),
                .stream(Script.text("Retried answer.")),
            ])
            var hints: [String] = []
            var followUp = Data()
            try await S.run(tools: [lookup], capabilities: capabilities, script: script) { h in
                try await h.sendAndWait("Draw a cat and look cats up.", tools: true)
                let reply = try #require(h.session.messages.last { $0.role == .assistant })
                try await FDConvPromptCacheTests.retry(h, reply)
                try await h.settle()
                #expect(h.script.bodies.count == 4, "two requests for the turn and two for its retry: \(h.script.bodies.count)")
                #expect(h.rows.last == "assistant Retried answer.", "\(h.rows)")
                hints = FDConvPromptCacheTests.hints(h)
                followUp = try #require(h.script.bodies.last)
                let strays = DataAreaScan.strays(in: h.store.root)
                #expect(strays.isEmpty, "stray files in conversation root: \(strays)")
            }
            return (hints, followUp)
        }

        let withoutImages = try await runRetry(withImages: false)
        let withImages = try await runRetry(withImages: true)
        #expect(withoutImages.hints.isEmpty, "without images: no cache reset on a clean retry: \(withoutImages.hints)")
        #expect(withImages.hints == withoutImages.hints, "with images (\(visual)): same prompt cache hints as without images: \(withImages.hints)")
        #expect(!String(decoding: withImages.followUp, as: UTF8.self).contains("Received an image"))
        if visual {
            #expect(!Self.imageURLs(withImages.followUp).isEmpty, "a vision model receives the generated image on the retried follow-up")
        } else {
            #expect(Self.imageURLs(withImages.followUp).isEmpty, "a non-vision model receives zero image URLs on the retried follow-up")
        }
    }

    // MARK: Never Written, Never Lost

    /// A partial image of a rewound attempt (`streamRewind`) is dropped from the assistant row and never written.
    @Test @MainActor
    func `the image of an attempt kwwk asks again for is never written`() async throws {
        let restore = S.allowingOneRetry()
        defer { restore() }
        let broken = [Script.chunk(["role": "assistant", "content": "Hel", "images": [Self.image(5)]])]
        let whole = [Script.chunk(["role": "assistant", "content": "Hello.", "images": [Self.image(6)]]), Script.chunk([:], finish: "stop"), Script.done]
        try await S.run(script: Script([.lost(broken), .stream(whole)])) { h in
            try await h.sendAndWait("Draw.")
            #expect(h.script.bodies.count == 2)
            #expect(h.records == ["user Draw.", "assistant stop Hello. +1 image"], "\(h.records)")
            #expect(h.rows == ["user Draw.", "assistant Hello."], "\(h.rows)")
            #expect(Self.shownAssistantImages(h).map { $0.bytes } == [Self.stored(6)])
            let files = Self.assistantImageBlocks(h.store.tree).compactMap(\.fd?.file)
            #expect(files == [ConversationAttachmentFile.fileName(for: Self.stored(6), type: ConversationAttachmentFile.detectType(Self.stored(6)))])
            await h.reopen()
            #expect(Self.shownAssistantImages(h).map { $0.bytes } == [Self.stored(6)])
        }
    }

    /// Connection drops after an image came: kept natively on the aborted assistant record, followed by the error.
    @Test @MainActor
    func `a connection that breaks after an image keeps the image on the aborted assistant reply`() async throws {
        let broken = [Script.chunk(["role": "assistant", "content": "Hel", "images": [Self.image(5)]])]
        try await S.run(script: Script([.lost(broken), .stream(Script.text("Never sent."))])) { h in
            try await h.sendAndWait("Draw.")
            #expect(h.script.bodies.count == 1)
            let records = h.records
            #expect(Array(records.prefix(2)) == ["user Draw.", "assistant aborted Hel +1 image"], "\(records)")
            #expect(records.count == 3 && records.last?.hasPrefix("assistant error ") == true, "\(records)")
            #expect(Self.shownAssistantImages(h).map { $0.bytes } == [Self.stored(5)])
            let rows = h.rows
            await h.reopen()
            #expect(h.rows == rows, "\(h.rows)")
            #expect(Self.shownAssistantImages(h).map { $0.bytes } == [Self.stored(5)])
        }
    }

    // MARK: Stopped, Crashed

    /// Stopped mid-reply after an image came: image stays inside the aborted assistant record (whether with text or
    /// image-only), then the cancel hint. Zero user holder rows.
    @Test(arguments: [true, false]) @MainActor
    func `stopped after an image: the image is kept on the aborted assistant reply`(withText: Bool) async throws {
        let first = [Script.chunk(["role": "assistant", "content": withText ? "Here" : ""]), Script.chunk(["images": [Self.image(7)]])]
        try await S.run(script: Script([.held(first, then: [Script.chunk([:], finish: "stop"), Script.done])])) { h in
            let finished = h.send("Draw.")
            try await ConvTest.waitUntil(timeout: .seconds(30)) { !Self.shownAssistantImages(h).isEmpty }
            h.session.cancelCurrentTask {}
            try await ConvTest.waitUntil(timeout: .seconds(30)) { finished.value }
            let cancelled = FDConvCoverageTests.cancelled
            let expectedRecord = withText ? "assistant aborted Here +1 image" : "assistant aborted  +1 image"
            #expect(h.records == ["user Draw.", expectedRecord, "hint \(cancelled)"], "\(h.records)")
            let rows = ["user Draw.", withText ? "assistant Here" : "assistant ", "hint \(cancelled)"]
            #expect(h.rows == rows, "\(h.rows)")
            await h.reopen()
            #expect(h.rows == rows, "\(h.rows)")
            #expect(Self.shownAssistantImages(h).map { $0.bytes } == [Self.stored(7)])
        }
    }

    /// Crash recovery after an image came (with or without text, with or without backgrounding): the draft holds the
    /// `.image` block inside `draft.reply.content` (`holders == nil`), and the next open writes one aborted assistant
    /// record carrying the image, once.
    @Test(arguments: [(true, false), (true, true), (false, false), (false, true)]) @MainActor
    func `a crash after an image keeps it on the next open, once`(withText: Bool, background: Bool) async throws {
        let first = [Script.chunk(["role": "assistant", "content": withText ? "Here" : ""]), Script.chunk(["images": [Self.image(8)]])]
        let script = Script([.stream(Script.text("Hi.")), .held(first, then: [Script.chunk(["content": " it is."]), Script.chunk([:], finish: "stop"), Script.done])])
        try await S.run(script: script) { h in
            try await h.sendAndWait("Hello.")
            let finished = h.send("Draw.")
            try await ConvTest.waitUntil(timeout: .seconds(30)) { !Self.shownAssistantImages(h).isEmpty }
            if background { S.goToBackgroundAndBack() }
            try await h.settle()
            let manager = FileManager.default
            let package = h.store.packageURL
            let crashed = manager.temporaryDirectory.appendingPathComponent("crashed-\(UUID().uuidString)", isDirectory: true)
            let draftURL = h.store.replyDraftURL
            let crashedDraft = manager.temporaryDirectory.appendingPathComponent("crashed-draft-\(UUID().uuidString).json", isDirectory: false)
            try manager.copyItem(at: package, to: crashed)
            try manager.copyItem(at: draftURL, to: crashedDraft)
            defer {
                try? manager.removeItem(at: crashed)
                try? manager.removeItem(at: crashedDraft)
            }
            h.script.release()
            try await ConvTest.waitUntil(timeout: .seconds(30)) { finished.value }

            var draft = try JSONDecoder().decode(FDConvStore.ReplyDraft.self, from: Data(contentsOf: crashedDraft))
            #expect(draft.holders == nil)
            let draftImages = draft.reply.content.compactMap { if case let .image(img) = $0 { img } else { nil } }
            #expect(draftImages.count == 1)
            #expect((draft.interruptedId != nil) == background)
            draft.launchId = "a-process-that-crashed"
            try JSONEncoder().encode(draft).write(to: draftURL)
            try manager.removeItem(at: package)
            try manager.copyItem(at: crashed, to: package)

            let expectedReplyRecord = withText ? "assistant aborted Here +1 image" : "assistant aborted  +1 image"
            let expected = ["user Hello.", "assistant stop Hi.", "user Draw.", expectedReplyRecord]
            await h.reopen()
            #expect(h.records == expected, "\(h.records)")
            #expect(h.rows == ["user Hello.", "assistant Hi.", "user Draw.", withText ? "assistant Here" : "assistant "], "\(h.rows)")
            #expect(Self.shownAssistantImages(h).map { $0.bytes } == [Self.stored(8)])
            #expect(!manager.fileExists(atPath: h.store.replyDraftURL.path))
            await h.reopen()
            #expect(h.records == expected, "\(h.records)")
            #expect(FDConv.piLastLinePath(h.store.tree) == FDConv.livePath(h.store.tree))
        }
    }

    // MARK: Retry, Previous Versions, Restore, Delete, Delete w/ After

    /// Regenerating (Retry) an image-only assistant reply moves the first image into previous versions (with
    /// `versionAttachments` returning it), switching restores the first image cleanly, and deleting the reply or
    /// `deleteCurrentAndAfter` leaves zero orphan image rows.
    @Test @MainActor
    func `retry, previous versions restore, delete and delete-after on image-only assistant replies leave zero orphan rows`() async throws {
        let first = [Script.chunk(["role": "assistant", "content": ""]), Script.chunk(["images": [Self.image(21)]]), Script.chunk([:], finish: "stop"), Script.done]
        let second = [Script.chunk(["role": "assistant", "content": "Version two caption."]), Script.chunk(["images": [Self.image(22)]]), Script.chunk([:], finish: "stop"), Script.done]
        let third = [Script.chunk(["role": "assistant", "content": ""]), Script.chunk(["images": [Self.image(23)]]), Script.chunk([:], finish: "stop"), Script.done]
        try await S.run(script: Script([.stream(first), .stream(second), .stream(third)])) { h in
            try await h.sendAndWait("Draw something.")
            let initialReply = try #require(h.session.messages.last { $0.role == .assistant })
            #expect(initialReply.document.isEmpty && Self.shownAssistantImages(h).map(\.bytes) == [Self.stored(21)])

            // Retry the image-only reply -> second version becomes active, first version enters previousVersions.
            try await FDConvPromptCacheTests.retry(h, initialReply)
            try await h.settle()
            let currentReply = try #require(h.session.messages.last { $0.role == .assistant })
            #expect(currentReply.document == "Version two caption.")
            #expect(Self.shownAssistantImages(h).map(\.bytes) == [Self.stored(22)])
            let versions = h.session.previousVersions(of: currentReply)
            #expect(versions.count == 1 && versions[0].document.isEmpty, "\(versions)")
            let versionMap = h.session.versionAttachments(for: currentReply.objectId)
            #expect(versionMap[versions[0].id]?.map(\.imageRepresentation) == [Self.stored(21)], "previous version exposes its image attachment")

            // Restore the image-only previous version -> first image returns, second version enters previousVersions.
            h.session.restorePreviousVersion(id: versions[0].id, for: currentReply.objectId)
            try await h.settle()
            let restored = try #require(h.session.messages.last { $0.role == .assistant })
            #expect(restored.document.isEmpty && Self.shownAssistantImages(h).map(\.bytes) == [Self.stored(21)])
            let afterRestoreVersions = h.session.previousVersions(of: restored)
            #expect(afterRestoreVersions.count == 1 && afterRestoreVersions[0].document == "Version two caption.")

            // Add a second turn with an image-only reply, then delete that reply -> zero orphan rows remain.
            try await h.sendAndWait("Draw another.")
            let secondTurnReply = try #require(h.session.messages.last { $0.role == .assistant })
            #expect(Self.shownAssistantImages(h).map(\.bytes) == [Self.stored(21), Self.stored(23)])
            h.session.delete(messageIdentifier: secondTurnReply.objectId)
            try await h.settle()
            #expect(h.rows == ["user Draw something.", "assistant ", "user Draw another."], "\(h.rows)")
            #expect(Self.shownAssistantImages(h).map(\.bytes) == [Self.stored(21)])

            // Delete w/ After from the first user prompt -> conversation is completely empty, zero orphan image rows.
            let firstUser = try #require(h.session.messages.first { $0.role == .user })
            h.session.deleteCurrentAndAfter(messageIdentifier: firstUser.objectId)
            try await h.settle()
            #expect(h.session.messages.isEmpty && Self.shownAssistantImages(h).isEmpty && Self.userHolders(h.store.tree).isEmpty)
        }
    }

    // MARK: Tool-Returned Images On 6.0

    /// A tool returning an image in a live 6.0 session stores the image natively inside `PIToolResultMessage.content`,
    /// attaches it to the `toolHint` row (never creating a user holder row), persists across reopen, sends the image to
    /// `.visual` models on follow-up and subsequent turns, and omits image bytes for non-`.visual` models.
    @Test(arguments: [true, false]) @MainActor
    func `tool-returned image: stored natively in PIToolResultMessage, attached to toolHint, zero user holder row`(visual: Bool) async throws {
        let snapshotTool = PromptCacheTools.snapshot
        let call: [String: Any] = ["index": 0, "id": "call_snap", "type": "function", "function": ["name": "snapshot", "arguments": #"{"reason":"Capture image"}"#]]
        let calling = [Script.chunk(["role": "assistant", "content": "Taking a snapshot."]), Script.chunk(["tool_calls": [call]]), Script.chunk([:], finish: "tool_calls"), Script.done]
        let script = Script([.stream(calling), .stream(Script.text("Captured the snapshot.")), .stream(Script.text("Looks good."))])
        let capabilities: Set<ModelCapabilities> = visual ? [.tool, .visual] : [.tool]
        try await S.run(tools: [snapshotTool], capabilities: capabilities, script: script) { h in
            try await h.sendAndWait("Take a snapshot.", tools: true)
            #expect(Self.userHolders(h.store.tree).isEmpty, "zero user holder rows for tool images")
            #expect(Self.toolResultImageBlocks(h.store.tree).count == 1)
            #expect(h.records == [
                "user Take a snapshot.", "system", "assistant toolUse Taking a snapshot. calls call_snap",
                "toolResult call_snap Collected 1 attachments from tool snapshot. +1 image",
                "assistant stop Captured the snapshot.",
            ], "\(h.records)")
            let toolRow = try #require(h.session.messages.first { $0.role == .toolHint })
            #expect(h.session.attachments(for: toolRow.objectId).count == 1)
            #expect(Self.shownToolImages(h).count == 1)
            #expect(h.session.messages.filter { $0.role == .user }.count == 1, "only the real user prompt")

            // Follow-up request carried the tool image for `.visual` models only.
            let bodies = h.script.bodies
            try #require(bodies.count == 2)
            #expect(Self.imageURLs(bodies[1]).count == (visual ? 1 : 0))

            // Reopen from disk -> tool image still attached to toolHint row, zero user holder rows.
            let expectedBytes = try #require(Self.shownToolImages(h).first?.bytes)
            await h.reopen()
            #expect(Self.shownToolImages(h).map(\.bytes) == [expectedBytes])
            #expect(h.session.messages.filter { $0.role == .user }.count == 1)

            // Next turn after reopen continues and still carries the tool image for `.visual` only.
            try await h.sendAndWait("Describe it.", tools: true)
            let next = try #require(h.script.bodies.last)
            #expect(Self.imageURLs(next).count == (visual ? 1 : 0))
            #expect(try WireJSON.continues(bodies[1], into: next), "next turn continues follow-up byte for byte")

            if visual {
                // Export native tool-image package + projection dump for fdconv_pi_compat.ts.
                let exportRoot = FDConv.outputDirectory("assistant-images")
                let target = exportRoot.appendingPathComponent("tool-image", isDirectory: true).appendingPathComponent(h.store.packageURL.lastPathComponent, isDirectory: true)
                try? FileManager.default.removeItem(at: target)
                try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try FileManager.default.copyItem(at: h.store.packageURL, to: target)
                try FDConv.writeProjectionDump(ConversationTree(data: Data(contentsOf: h.store.jsonlURL)), packageURL: target)
            }
        }
    }

    // MARK: Gemini

    /// Gemini's `inlineData` images as kwwk decodes them: thought drafts are ignored, real images are kept with their
    /// signature, and request projection emits only the transient `user([image_url])` carrier (no `"Received an image"`).
    @Test
    func `Gemini inline images: decoded by kwwk, drafts left out, projected as transient visual carrier`() async throws {
        let png = Self.png(9)
        let chunk: [String: Any] = [
            "candidates": [[
                "content": ["role": "model", "parts": [
                    ["inlineData": ["mimeType": "image/png", "data": Self.png(10).base64EncodedString()], "thought": true],
                    ["text": "Here it is."],
                    ["inlineData": ["mimeType": "image/png", "data": png.base64EncodedString()], "thoughtSignature": "c2lnbmF0dXJl"],
                ]],
                "finishReason": "STOP",
            ]],
        ]
        let line = "data: " + String(decoding: try JSONSerialization.data(withJSONObject: chunk), as: UTF8.self) + "\n\n"
        let provider = GoogleGeminiProvider(client: Script([.stream([line])]), defaultAPIKey: "test-key")
        let model = KWWKAI.Model(id: "gemini-image", api: provider.api, provider: "google", baseURL: "https://gemini.invalid", input: [.text, .image])
        let stream = provider.stream(model: model, context: KWWKAI.Context(messages: [.user(KWWKAI.UserMessage(text: "Draw.", timestamp: 1))]), options: nil)
        for await _ in stream {}
        let message = await stream.result()
        let images = KWWKGeneratedImages.images(of: message.content)
        #expect(images == [KWWKAI.ImageContent(data: png.base64EncodedString(), mimeType: "image/png", thoughtSignature: "c2lnbmF0dXJl")], "\(message.content)")
        #expect(images.compactMap(KWWKGeneratedImages.stored) == [Self.stored(9)])

        let transcript: [KWWKAI.Message] = [.user(KWWKAI.UserMessage(text: "Draw.", timestamp: 1)), .assistant(message), .user(KWWKAI.UserMessage(text: "Thanks.", timestamp: 3))]
        let sent = await KWWKRequestPasses.replacingGeneratedImages(transcript, capabilities: [.visual])
        guard sent.count == 4, case let .assistant(reply) = sent[1], case let .user(carrier) = sent[2], case let .user(thanks) = sent[3] else {
            Issue.record("unexpected transcript \(sent)")
            return
        }
        #expect(reply.content == [.text(KWWKAI.TextContent(text: "Here it is."))])
        #expect(carrier.content == [.image(KWWKAI.ImageContent(data: Self.stored(9).base64EncodedString(), mimeType: "image/png"))])
        #expect(thanks.content == [.text(KWWKAI.TextContent(text: "Thanks."))])
    }
}
