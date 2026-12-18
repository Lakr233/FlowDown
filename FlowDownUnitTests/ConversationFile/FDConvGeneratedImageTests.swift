@testable import ChatClientKit
@preconcurrency @testable import FlowDown
import Foundation
import KWWKAgent
import KWWKAI
@testable import Storage
import Testing
import UIKit

/// Images a model generates, on the 6.0 path as on today's (`doMainInferenceOnce`): each valid image a holder row after the
/// reply ("Received an image", the image as an attachment named "Generated Image", "Generated Image #2", …), shown as it
/// comes; a reply that brought images and no text says "Received an image" ("Received 2 images."). Written as the step-1
/// converter writes today's rows (a user record with the image block and the text, `fd.attachmentHolder`, no group,
/// after the reply's record), read back as the same rows, and sent as today sends the holder rows from the next request on.
/// The comparison with today's path on the same server (rows, request bytes, the converter's records) is
/// `FDConvAcceptanceTests`' "accept-images".
@Suite(.serialized, .globalAppState)
struct FDConvGeneratedImageTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    typealias S = FDConvSessionTests
    typealias Script = FDConvSessionTests.Script

    // MARK: Helpers

    static func png(_ seed: Int) -> Data { FDSeedScriptedServer.makePNG(width: 24, height: 16, seed: seed) }

    /// The bytes today keeps for a generated image (`ImageAttachmentProcessor.sendablePayload`).
    static func stored(_ seed: Int) -> Data { ImageAttachmentProcessor.sendablePayload(for: png(seed))?.data ?? png(seed) }

    /// OpenRouter's `delta.images` entry for an image.
    static func image(_ data: Data) -> [String: Any] {
        ["type": "image_url", "image_url": ["url": "data:image/png;base64," + data.base64EncodedString()]]
    }

    static func image(_ seed: Int) -> [String: Any] { image(png(seed)) }

    static let notAnImage = image(Data("not an image".utf8))

    static var holder: String { KWWKGeneratedImages.holderText }

    /// The holder records of the active branch.
    static func holders(_ tree: ConversationTree) -> [PIUserMessage] {
        S.entries(tree) { _ in true }.compactMap { entry -> PIUserMessage? in
            guard case let .message(.user(user)) = entry.body, user.fd?.attachmentHolder == true else { return nil }
            return user
        }
    }

    static func imageBlocks(_ user: PIUserMessage) -> [PIImageContent] {
        guard case let .blocks(blocks) = user.content else { return [] }
        return blocks.compactMap { if case let .image(image) = $0 { image } else { nil } }
    }

    /// The attachments of the holder rows shown: their names and bytes.
    @MainActor
    static func shownImages(_ h: S.Harness) -> [(name: String, bytes: Data)] {
        h.session.messages.filter { $0.role == .user && $0.document == holder }.flatMap { row in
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

    /// OpenRouter's `delta.images` with text (and a payload that is not an image, skipped as today skips it): the holder
    /// row shows as the image comes, the draft keeps it while the reply streams, and its record is written after the
    /// reply's, as the converter writes today's holder row: the image block (the bytes today keeps, in the package, the
    /// preview the same file, the name, the size, the attachment's id and storage suffix) and the text. The rows read back
    /// are the same, and the next request sends the image and "Received an image" after the reply, as today; it starts
    /// with the request before.
    @Test @MainActor
    func `an image with text: shown as it comes, written after the reply as converted, read back and sent as today`() async throws {
        let first = [Script.chunk(["role": "assistant", "content": "Here is a cat."]), Script.chunk(["images": [Self.image(1), Self.notAnImage]])]
        let script = Script([.held(first, then: [Script.chunk([:], finish: "stop"), Script.done]), .stream(Script.text("You are welcome."))])
        try await S.run(script: script) { h in
            let finished = h.send("Draw a cat.")
            try await ConvTest.waitUntil(timeout: .seconds(30)) { h.rows.last == "user \(Self.holder)" }
            // Live: the holder row after the reply's, its image named as today names it; nothing of it in the file yet.
            #expect(h.rows == ["user Draw a cat.", "assistant Here is a cat.", "user \(Self.holder)"], "\(h.rows)")
            #expect(Self.shownImages(h).map { $0.name } == ["Generated Image"] && Self.shownImages(h).map { $0.bytes } == [Self.stored(1)])
            #expect(Self.holders(h.store.tree).isEmpty)
            let draft = try #require(h.store.readReplyDraft())
            let holderRow = try #require(h.session.messages.last)
            #expect(draft.holders?.map(\.id) == [holderRow.objectId], "\(String(describing: draft.holders))")
            h.script.release()
            try await ConvTest.waitUntil(timeout: .seconds(30)) { finished.value }
            #expect(!FileManager.default.fileExists(atPath: h.store.replyDraftURL.path))

            #expect(h.records == ["user Draw a cat.", "assistant stop Here is a cat.", "user \(Self.holder) +1 image"], "\(h.records)")
            let written = try #require(Self.holders(h.store.tree).first)
            #expect(written.fd == MessageFD(attachmentHolder: true))
            guard case let .blocks(blocks) = written.content, blocks.count == 2, case let .image(block) = blocks[0], case let .text(text) = blocks[1] else {
                Issue.record("unexpected holder \(written)")
                return
            }
            #expect(text == PITextContent(text: Self.holder))
            let stored = Self.stored(1)
            let file = ConversationAttachmentFile.fileName(for: stored, type: ConversationAttachmentFile.detectType(stored))
            let attachment = try #require(h.session.attachments(for: holderRow.objectId).first)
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
            #expect(Self.shownImages(h).map { $0.name } == ["Generated Image"] && Self.shownImages(h).map { $0.bytes } == [stored])

            try await h.sendAndWait("Thanks.")
            let bodies = h.script.bodies
            try #require(bodies.count == 2)
            #expect(try WireJSON.continues(bodies[0], into: bodies[1]), "the next request starts with the one before")
            let head = KWWKBridgeTests.messages(bodies[0]).count
            #expect(Self.messages(bodies[1], after: head) == [
                "assistant Here is a cat.", "user [image data:image/png;base64,]", "user \(Self.holder)", "user Thanks.",
            ], "\(Self.messages(bodies[1], after: head))")
            #expect(Self.imageURLs(bodies[1]) == [Self.dataURL(stored)])
            #expect(!String(decoding: bodies[1], as: UTF8.self).contains("image omitted"))
            #expect(h.databaseRows.messages == 0 && h.databaseRows.attachments == 0)
        }
    }

    // MARK: Without Text, Several

    /// Two images and no text, from a model flagged for image output (the model editor's Modalities) and from one that is
    /// not: both are sent to and keep their images. The reply says "Received 2 images.", today's text; the holders are
    /// named "Generated Image" and "Generated Image #2"; a model without `.visual` gets the holders' text only, as today.
    @Test(arguments: [(#"{"modalities":["image","text"]}"#, true), ("", true), ("", false)]) @MainActor
    func `two images without text, from a model flagged for images or not`(bodyFields: String, visual: Bool) async throws {
        let painted = [
            Script.chunk(["role": "assistant", "content": ""]), Script.chunk(["images": [Self.image(2)]]), Script.chunk(["images": [Self.image(3)]]),
            Script.chunk([:], finish: "stop"), Script.done,
        ]
        let capabilities: Set<ModelCapabilities> = visual ? [.tool, .visual] : [.tool]
        try await S.run(capabilities: capabilities, bodyFields: bodyFields, script: Script([.stream(painted)])) { h in
            try await h.sendAndWait("Draw two.")
            let expected = ["user Draw two.", "assistant Received 2 images.", "user \(Self.holder)", "user \(Self.holder)"]
            #expect(h.rows == expected, "\(h.rows)")
            #expect(h.records == ["user Draw two.", "assistant stop Received 2 images.", "user \(Self.holder) +1 image", "user \(Self.holder) +1 image"], "\(h.records)")
            #expect(Self.shownImages(h).map { $0.name } == ["Generated Image", "Generated Image #2"])
            #expect(Self.shownImages(h).map { $0.bytes } == [Self.stored(2), Self.stored(3)])
            #expect(Self.holders(h.store.tree).flatMap(Self.imageBlocks).map(\.fd?.name) == ["Generated Image", "Generated Image #2"])
            await h.reopen()
            #expect(h.rows == expected, "\(h.rows)")
            #expect(Self.shownImages(h).map { $0.name } == ["Generated Image", "Generated Image #2"])

            try await h.sendAndWait("Nice.")
            let body = try #require(h.script.bodies.last)
            let head = KWWKBridgeTests.messages(try #require(h.script.bodies.first)).count
            let image = "user [image data:image/png;base64,]"
            #expect(Self.messages(body, after: head) == ["assistant Received 2 images."] + (visual ? [image, "user \(Self.holder)", image] : ["user \(Self.holder)"])
                + ["user \(Self.holder)", "user Nice."], "\(Self.messages(body, after: head))")
            #expect(Self.imageURLs(body) == (visual ? [Self.dataURL(Self.stored(2)), Self.dataURL(Self.stored(3))] : []))
        }
    }

    // MARK: With A Tool Call

    /// An image in a reply that calls a tool: the holder row comes after the reply's and before the tool's, as today; in
    /// the file its record is between the reply's and the result's, where the converter puts today's holder row. The
    /// follow-up sends the image after the result (today's leaves it out until the next turn, the one difference); the
    /// next turn, after a reopen, starts with the follow-up's request byte for byte, and sends what today sends.
    @Test @MainActor
    func `an image with a tool call: the holder before the tool's row, sent after the result, the next turn continues`() async throws {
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
                "user Draw a cat and look cats up.", "system", "assistant toolUse Drawing it, then looking it up. calls call_1", "user \(Self.holder) +1 image",
                "toolResult call_1 Cats are soft.", "assistant stop Cats are soft, says the lookup.",
            ], "\(h.records)")
            let rows = h.rows
            #expect(rows.filter { !$0.hasPrefix("toolHint") } == [
                "user Draw a cat and look cats up.", "assistant Drawing it, then looking it up.", "user \(Self.holder)", "assistant Cats are soft, says the lookup.",
            ], "\(rows)")
            #expect(rows.firstIndex(of: "user \(Self.holder)")! < rows.firstIndex { $0.hasPrefix("toolHint") }!, "\(rows)")

            let bodies = h.script.bodies
            try #require(bodies.count == 2)
            let head = KWWKBridgeTests.messages(bodies[0]).count
            let image = "user [image data:image/png;base64,]"
            #expect(Self.messages(bodies[1], after: head) == ["assistant Drawing it, then looking it up. calls call_1", "tool Cats are soft.", image, "user \(Self.holder)"],
                    "\(Self.messages(bodies[1], after: head))")

            await h.reopen()
            #expect(h.rows == rows, "\(h.rows)")
            try await h.sendAndWait("Thanks.", tools: true)
            let next = try #require(h.script.bodies.last)
            #expect(try WireJSON.continues(bodies[1], into: next), "the next turn starts with the follow-up's request")
            #expect(Self.messages(next, after: KWWKBridgeTests.messages(bodies[1]).count) == ["assistant Cats are soft, says the lookup.", "user Thanks."])
            #expect(Self.imageURLs(next) == [Self.dataURL(Self.stored(4))])
        }
    }

    // MARK: A Model That Does Not See Images (Ato 5706, Item 1)

    /// Ato 5706, item 1: a model that does not see images (no `.visual`) and is not flagged for image output gets no image
    /// in the follow-up after a reply that generated one and called a tool, as today's next turn sends the holder row to
    /// such a model: nothing for the image (`ConversationAttachmentRenderer` leaves out an image without `.visual` that has
    /// no text), then "Received an image". The image is still kept; the follow-up is the request the file sends (the next
    /// turn, built from the file after a reopen, starts with it byte for byte), and the next turn sends no image either.
    @Test @MainActor
    func `an image with a tool call to a model without vision: the follow-up sends the holder's text and no image, the next turn continues`() async throws {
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
                "user Draw a cat and look cats up.", "system", "assistant toolUse Drawing it, then looking it up. calls call_1", "user \(Self.holder) +1 image",
                "toolResult call_1 Cats are soft.", "assistant stop Cats are soft, says the lookup.",
            ], "\(h.records)")
            let holderRow = try #require(h.session.messages.first { $0.role == .user && $0.document == Self.holder })
            let kept = h.session.attachments(for: holderRow.objectId)
            #expect(kept.map(\.imageRepresentation) == [Self.stored(12)], "the image is kept")
            // Today's next turn sends nothing for this holder's image to the model.
            let today = await ConversationAttachmentRenderer.messages(for: kept.compactMap(\.editorAttachment), modelCapabilities: [.tool])
            #expect(today.isEmpty, "\(today)")

            let bodies = h.script.bodies
            try #require(bodies.count == 2)
            let head = KWWKBridgeTests.messages(bodies[0]).count
            #expect(Self.messages(bodies[1], after: head) == ["assistant Drawing it, then looking it up. calls call_1", "tool Cats are soft.", "user \(Self.holder)"],
                    "\(Self.messages(bodies[1], after: head))")
            #expect(Self.imageURLs(bodies[1]).isEmpty)
            let followUp = String(decoding: bodies[1], as: UTF8.self)
            #expect(!followUp.contains("image_url") && !followUp.contains("image omitted"))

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

    // MARK: Counted When Trimming (Ato 5706, Item 2)

    /// Ato 5706, item 2: near the context length, the follow-up after a reply that generated images and called a tool
    /// sends the images' holders, and the context cut counts them as they are sent. A model that sees images: the four
    /// images (512 each, as today counts an image of a user message) do not fit with the earlier turn, which is left out,
    /// with the cut's note and today's hint for a cut against the request before; the next turn keeps the cut. A model that
    /// does not: only the holders' texts go, they fit, and nothing is left out.
    @Test(arguments: [true, false]) @MainActor
    func `near the context length, a follow-up's generated images are counted, for a model that sees them only`(visual: Bool) async throws {
        typealias P = FDConvPromptCacheTests
        let lookup = PromptCacheTools.StubTool("lookup", strict: false) { _ in .init(text: "Cats are soft.") }
        let call: [String: Any] = ["index": 0, "id": "call_1", "type": "function", "function": ["name": "lookup", "arguments": #"{"query":"cats"}"#]]
        let painted = [
            Script.chunk(["role": "assistant", "content": "Drawing four, then looking it up."]), Script.chunk(["images": [13, 14, 15, 16].map { Self.image($0) }]),
            Script.chunk(["tool_calls": [call]]), Script.chunk([:], finish: "tool_calls"), Script.done,
        ]
        let script = Script([
            .stream(Script.text(P.long("Answer A"))), .stream(painted), .stream(Script.text("Cats are soft, says the lookup.")),
            .stream(Script.text("You are welcome.")),
        ])
        try await S.run(tools: [lookup], capabilities: visual ? [.tool, .visual] : [.tool], context: .short_4k, script: script) { h in
            try await h.sendAndWait(P.long("Topic A"), tools: true)
            try await h.sendAndWait("Draw four cats and look cats up.", tools: true)
            let bodies = h.script.bodies
            try #require(bodies.count == 3, "\(h.rows)")
            let earlier = ["Topic A\\nword", "Answer A\\nword"]
            let first = String(decoding: bodies[1], as: UTF8.self)
            #expect(earlier.allSatisfy { first.contains($0) } && P.note(bodies[1]) == nil, "the first request of the turn fits")

            let followUp = String(decoding: bodies[2], as: UTF8.self)
            let image = "user [image data:image/png;base64,]"
            let holders = Array(repeating: (visual ? [image] : []) + ["user \(Self.holder)"], count: 4).flatMap { $0 }
            let tail = ["assistant Drawing four, then looking it up. calls call_1", "tool Cats are soft."] + holders
            #expect(Array(Self.messages(bodies[2]).suffix(tail.count)) == tail, "\(Self.messages(bodies[2]))")
            #expect(Self.imageURLs(bodies[2]) == (visual ? [13, 14, 15, 16].map { Self.dataURL(Self.stored($0)) } : []))
            if visual {
                #expect(!earlier.contains { followUp.contains($0) }, "the earlier turn is left out")
                #expect(P.note(bodies[2])?.contains("user: Topic A") == true, "\(String(describing: P.note(bodies[2])))")
                #expect(P.hints(h) == [P.contextTrimmed], "\(h.rows)")
            } else {
                #expect(earlier.allSatisfy { followUp.contains($0) } && P.note(bodies[2]) == nil, "nothing is left out")
                #expect(P.hints(h).isEmpty, "\(h.rows)")
            }

            try await h.sendAndWait("Thanks.", tools: true)
            #expect(try WireJSON.continues(bodies[2], into: #require(h.script.bodies.last)), "the next turn starts with the follow-up's request")
            #expect(P.hints(h) == (visual ? [P.contextTrimmed] : []), "\(h.rows)")
            for body in h.script.bodies { #expect(FDConvReviewTests.wireProblems(body).isEmpty, "\(FDConvReviewTests.wireProblems(body))") }
        }
    }

    /// Ato 5706, item 2, on the cut itself (`KWWKContextTrim.transform`): a follow-up is estimated as it is sent, with its
    /// holders, the image counted as today counts an image of a user message (512) for a model with `.visual` and the
    /// holder's text for every model (the transcript as kwwk holds it counts neither). Where the follow-up fits without
    /// the image and not with it, a model that sees images has the earlier turn left out and one that does not is sent as
    /// it is; with nothing earlier to leave out it goes out whole, as today sends a follow-up after tool calls that does not
    /// fit, and the turn does not fail.
    @Test
    func `the context cut estimates a follow-up with its holders, the image only for a model that sees it`() async throws {
        let image = KWWKAI.ImageContent(data: Self.png(17).base64EncodedString(), mimeType: "image/png")
        let call = KWWKAI.ToolCall(id: "call_1", name: "lookup", arguments: .object(["query": .string("cats")]))
        func assistant(_ content: [KWWKAI.AssistantBlock], _ stopReason: KWWKAI.StopReason, _ timestamp: Int64) -> KWWKAI.Message {
            .assistant(KWWKAI.AssistantMessage(content: content, api: "openai-completions", provider: "openai", model: "gpt-4.1", stopReason: stopReason, timestamp: timestamp))
        }
        let earlier: [KWWKAI.Message] = [
            .user(KWWKAI.UserMessage(text: FDConvPromptCacheTests.long("Topic A", words: 400), timestamp: 1)),
            assistant([.text(KWWKAI.TextContent(text: "Answer A."))], .stop, 2),
        ]
        let turn: [KWWKAI.Message] = [
            .user(KWWKAI.UserMessage(text: "Draw a cat and look cats up.", timestamp: 3)),
            assistant([.text(KWWKAI.TextContent(text: "Drawing it.")), .image(image), .toolCall(call)], .toolUse, 4),
            .toolResult(KWWKAI.ToolResultMessage(toolCallId: "call_1", toolName: "lookup", content: [.text(KWWKAI.TextContent(text: "Cats are soft."))], timestamp: 5)),
        ]
        func trim(_ contextLength: Int, _ capabilities: Set<ModelCapabilities>, history: Int) -> KWWKContextTrim {
            KWWKContextTrim(
                contextLength: contextLength, preservesThinking: false, historyCount: history, systemParts: ["You are FlowDown."], tools: [],
                capabilities: capabilities, reusing: nil,
            ) { _ in }
        }
        func estimate(_ messages: [KWWKAI.Message]) async -> Int {
            let probe = trim(.max, [], history: 0)
            return await Task.detached { probe.estimate(messages, note: nil) }.value
        }

        for (messages, history) in [(earlier + turn, earlier.count), (turn, 0)] {
            let seeing = await KWWKRequestPasses.replacingGeneratedImages(messages, capabilities: [.tool, .visual])
            let blind = await KWWKRequestPasses.replacingGeneratedImages(messages, capabilities: [.tool])
            let withImage = await estimate(seeing)
            let withText = await estimate(blind)
            let holdersLeftOut = await estimate(messages)
            #expect(withImage - withText >= 512, "the holder's image, as today counts an image of a user message: \(withImage) vs \(withText)")
            #expect(withText > holdersLeftOut, "the holder's text: \(withText) vs \(holdersLeftOut)")
            let limit = withImage - 1

            // A model without `.visual`: the holder's text only, which fits.
            let plain = trim(limit, [.tool], history: history)
            let plainSent = await plain.transform(messages)
            #expect(plainSent == blind)
            let plainRequest = plain.takeRequest()
            #expect(!plainRequest.made && !plainRequest.overflow && plainRequest.cutId == nil)

            // A model with `.visual`: the follow-up does not fit with the image.
            let visual = trim(limit, [.tool, .visual], history: history)
            let sent = await visual.transform(messages)
            let request = visual.takeRequest()
            #expect(!request.overflow, "a follow-up after tool calls never fails the turn")
            if history > 0 {
                #expect(request.made && request.cutId != nil, "the earlier turn is left out")
                #expect(sent.count < seeing.count && Array(seeing.suffix(sent.count)) == sent && !sent.contains(earlier[0]), "\(sent.count) of \(seeing.count)")
            } else {
                #expect(!request.made && request.cutId == nil && sent == seeing, "nothing earlier to leave out: sent whole")
            }
        }
    }

    /// The images fix's open point (step 3, commit 3.5): whether a request answers tool calls (`Request.followsToolCalls`,
    /// which decides whether a Retry's request resends the turn for the prompt cache, `resetReason(since:resendingTurn:)`)
    /// is read from the transcript before the holders of generated images go after the results. A follow-up after a
    /// reply that generated an image and called a tool answers tool calls, as it does without the image, for a model that
    /// sees images and one that does not; kwwk asking again keeps it; a turn's first request does not.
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
        func trim(_ capabilities: Set<ModelCapabilities>) -> KWWKContextTrim {
            KWWKContextTrim(
                contextLength: .max, preservesThinking: false, historyCount: 0, systemParts: ["You are FlowDown."], tools: [], capabilities: capabilities,
                reusing: nil,
            ) { _ in }
        }

        for capabilities: Set<ModelCapabilities> in [[.tool, .visual], [.tool]] {
            let imageHolders = capabilities.contains(.visual) ? 2 : 1
            for (messages, holders) in [(withImage, imageHolders), (withoutImage, 0)] {
                let follows = trim(capabilities)
                let sent = await follows.transform(messages)
                #expect(sent.count == messages.count + holders, "\(capabilities): \(sent.count)")
                if holders > 0 {
                    #expect(!KWWKContextTrim.followsToolCalls(sent), "the transcript as sent ends with the holder, after the result")
                }
                #expect(follows.takeRequest().followsToolCalls, "\(capabilities), \(holders) holders: a follow-up after tool calls")
                #expect(follows.takeRequest().followsToolCalls, "kwwk asking again for the same request keeps it")
            }
            let first = trim(capabilities)
            _ = await first.transform([user])
            #expect(!first.takeRequest().followsToolCalls, "the turn's first request resends the turn on a Retry")
        }
    }

    /// Session-level Retry test for the images fix's open point (step 3, commit 3.5): retrying after an image turn, when
    /// the retried reply generates an image and calls a tool, must pick the same prompt-cache hint as the same Retry
    /// without images (none). Before the fix, `followsToolCalls` ran after the holder was added, so the follow-up was
    /// treated as resending the turn and reported a spurious "earlier messages changed" cache reset.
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
        #expect(String(decoding: withImages.followUp, as: UTF8.self).contains(Self.holder), "the retried follow-up carried the generated-image holder")
        if visual {
            #expect(!Self.imageURLs(withImages.followUp).isEmpty, "a vision model receives the holder image on the retried follow-up")
        } else {
            #expect(Self.imageURLs(withImages.followUp).isEmpty, "a non-vision model receives only the holder text on the retried follow-up")
        }
    }

    // MARK: Never Written, Never Lost

    /// A partial image is never written: when kwwk asks again after the connection broke mid-reply (`streamRewind`; the
    /// run allows the one more attempt FlowDown does not ask for), the image of the broken attempt leaves the screen with
    /// its half; only the reply that came whole is written, with its own image.
    @Test @MainActor
    func `the image of an attempt kwwk asks again for is never written`() async throws {
        let restore = S.allowingOneRetry()
        defer { restore() }
        let broken = [Script.chunk(["role": "assistant", "content": "Hel", "images": [Self.image(5)]])]
        let whole = [Script.chunk(["role": "assistant", "content": "Hello.", "images": [Self.image(6)]]), Script.chunk([:], finish: "stop"), Script.done]
        try await S.run(script: Script([.lost(broken), .stream(whole)])) { h in
            try await h.sendAndWait("Draw.")
            #expect(h.script.bodies.count == 2)
            #expect(h.records == ["user Draw.", "assistant stop Hello.", "user \(Self.holder) +1 image"], "\(h.records)")
            #expect(h.rows == ["user Draw.", "assistant Hello.", "user \(Self.holder)"], "\(h.rows)")
            #expect(Self.shownImages(h).map { $0.bytes } == [Self.stored(6)])
            let files = Self.holders(h.store.tree).flatMap(Self.imageBlocks).compactMap(\.fd?.file)
            #expect(files == [ConversationAttachmentFile.fileName(for: Self.stored(6), type: ConversationAttachmentFile.detectType(Self.stored(6)))])
            await h.reopen()
            #expect(Self.shownImages(h).map { $0.bytes } == [Self.stored(6)])
        }
    }

    /// The connection breaks after an image came, and FlowDown does not ask again (one attempt, as today): the image is
    /// kept in its holder after what arrived of the reply, then the error, as today keeps the holder row it saved as the
    /// image came.
    @Test @MainActor
    func `a connection that breaks after an image keeps the image`() async throws {
        let broken = [Script.chunk(["role": "assistant", "content": "Hel", "images": [Self.image(5)]])]
        try await S.run(script: Script([.lost(broken), .stream(Script.text("Never sent."))])) { h in
            try await h.sendAndWait("Draw.")
            #expect(h.script.bodies.count == 1)
            let records = h.records
            #expect(Array(records.prefix(3)) == ["user Draw.", "assistant aborted Hel", "user \(Self.holder) +1 image"], "\(records)")
            #expect(records.count == 4 && records.last?.hasPrefix("assistant error ") == true, "\(records)")
            #expect(Self.shownImages(h).map { $0.bytes } == [Self.stored(5)])
            let rows = h.rows
            await h.reopen()
            #expect(h.rows == rows, "\(h.rows)")
            #expect(Self.shownImages(h).map { $0.bytes } == [Self.stored(5)])
        }
    }

    // MARK: Stopped, Crashed

    /// Stopped mid-reply after an image came: what arrived is kept, the text as the stopped record and the image in its
    /// holder after it (an image alone: its holder only), then today's hint. Today keeps the holder row it saved as the
    /// image came.
    @Test(arguments: [true, false]) @MainActor
    func `stopped after an image: the image is kept after what arrived of the reply`(withText: Bool) async throws {
        let first = [Script.chunk(["role": "assistant", "content": withText ? "Here" : ""]), Script.chunk(["images": [Self.image(7)]])]
        try await S.run(script: Script([.held(first, then: [Script.chunk([:], finish: "stop"), Script.done])])) { h in
            let finished = h.send("Draw.")
            try await ConvTest.waitUntil(timeout: .seconds(30)) { h.rows.last == "user \(Self.holder)" }
            h.session.cancelCurrentTask {}
            try await ConvTest.waitUntil(timeout: .seconds(30)) { finished.value }
            let cancelled = FDConvCoverageTests.cancelled
            let reply = withText ? ["assistant aborted Here"] : []
            #expect(h.records == ["user Draw."] + reply + ["user \(Self.holder) +1 image", "hint \(cancelled)"], "\(h.records)")
            let rows = ["user Draw."] + (withText ? ["assistant Here"] : []) + ["user \(Self.holder)", "hint \(cancelled)"]
            #expect(h.rows == rows, "\(h.rows)")
            await h.reopen()
            #expect(h.rows == rows, "\(h.rows)")
            #expect(Self.shownImages(h).map { $0.bytes } == [Self.stored(7)])
        }
    }

    /// The app stops mid-reply after an image came (a crash; with `background`, after it went to the background): the
    /// draft holds the image's holder, its file is in the package already, and the next open writes it after the
    /// reply's stopped record (or where the reply would go, when only the image came), once. Today's database keeps the
    /// holder row it saved as the image came, so the image survives a crash on both paths.
    @Test(arguments: [(true, false), (true, true), (false, false), (false, true)]) @MainActor
    func `a crash after an image keeps it on the next open, once`(withText: Bool, background: Bool) async throws {
        let first = [Script.chunk(["role": "assistant", "content": withText ? "Here" : ""]), Script.chunk(["images": [Self.image(8)]])]
        let script = Script([.stream(Script.text("Hi.")), .held(first, then: [Script.chunk(["content": " it is."]), Script.chunk([:], finish: "stop"), Script.done])])
        try await S.run(script: script) { h in
            try await h.sendAndWait("Hello.")
            let finished = h.send("Draw.")
            try await ConvTest.waitUntil(timeout: .seconds(30)) { h.rows.last == "user \(Self.holder)" }
            if background { S.goToBackgroundAndBack() }
            // What the main thread handed to the conversation's queue reaches the disk first (step 3, commit 3.5).
            try await h.settle()
            let manager = FileManager.default
            let package = h.store.packageURL
            let crashed = manager.temporaryDirectory.appendingPathComponent("crashed-\(UUID().uuidString)", isDirectory: true)
            // The draft is kept beside the folder of conversations (`Local/ReplyDrafts`), not in the package.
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
            #expect(draft.holders?.count == 1)
            #expect((draft.interruptedId != nil) == (background && withText))
            draft.launchId = "a-process-that-crashed"
            try JSONEncoder().encode(draft).write(to: draftURL)
            try manager.removeItem(at: package)
            try manager.copyItem(at: crashed, to: package)

            let reply = withText ? ["assistant aborted Here"] : []
            let expected = ["user Hello.", "assistant stop Hi.", "user Draw."] + reply + ["user \(Self.holder) +1 image"]
            await h.reopen()
            #expect(h.records == expected, "\(h.records)")
            #expect(h.rows == ["user Hello.", "assistant Hi.", "user Draw."] + (withText ? ["assistant Here"] : []) + ["user \(Self.holder)"], "\(h.rows)")
            #expect(Self.shownImages(h).map { $0.bytes } == [Self.stored(8)])
            #expect(!manager.fileExists(atPath: h.store.replyDraftURL.path))
            await h.reopen()
            #expect(h.records == expected, "\(h.records)")
            #expect(FDConv.piLastLinePath(h.store.tree) == FDConv.livePath(h.store.tree))
        }
    }

    // MARK: Gemini

    /// Gemini's `inlineData` images as kwwk decodes them at the pin (`GoogleGeminiProvider`; FlowDown sends no model through
    /// it yet, its cloud models are chat completions or Responses): a part with an image is an image block that keeps the
    /// part's signature, a draft drawn while thinking (`thought: true`) is never one. Such a block is kept with the bytes
    /// today keeps, and sent as its holder sends it.
    @Test
    func `Gemini inline images: decoded by kwwk, drafts left out, kept and sent as a holder`() async throws {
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
        guard sent.count == 5, case let .assistant(reply) = sent[1], case let .user(image) = sent[2], case let .user(text) = sent[3] else {
            Issue.record("unexpected transcript \(sent)")
            return
        }
        #expect(reply.content == [.text(KWWKAI.TextContent(text: "Here it is."))])
        #expect(image.content == [.image(KWWKAI.ImageContent(data: Self.stored(9).base64EncodedString(), mimeType: "image/png"))])
        #expect(text.content == [.text(KWWKAI.TextContent(text: Self.holder))])
    }
}
