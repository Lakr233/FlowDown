@testable import ChatClientKit
import Combine
@preconcurrency @testable import FlowDown
import Foundation
import ImageIO
import ObjectiveC
import Storage
import Testing
import UIKit
import UniformTypeIdentifiers

@Suite(.serialized)
struct PromptCacheTests {
    private typealias Harness = PromptCacheHarness

    // MARK: 1. Ten turns, each request a byte prefix of the next

    @Test @MainActor
    func `ten turns with images, tools, a denial, a failure, an unknown tool, reasoning and a language switch keep every request a byte prefix of the next and add no hint`() async throws {
        try await Harness.run(tools: PromptCacheTools.all, requiresConfirmation: true) { h in
            defer { AppLanguage.use(nil) }
            let turns = try await Self.tenTurns(h) {
                // Changing the app language relaunches the app: the session starts over from storage, with nothing in memory.
                AppLanguage.use("zh-Hans")
                #expect(String(localized: "Tool executed successfully with no output") == "工具执行成功但没有输出任何结果", "the language switch did not take effect: \(AppLanguage.diagnostics)")
                h.relaunch()
            }

            #expect(h.hints.isEmpty)
            let requests = turns.flatMap { $0 }
            #expect(turns.count == 10 && requests.count == 17)
            let firstAfterSwitch = turns.prefix(5).flatMap { $0 }.count
            let tools = try WireJSON.array("tools", in: requests[0].wire)
            for index in requests.indices.dropFirst() {
                let earlier = requests[index - 1].wire
                let later = requests[index].wire
                #expect(try WireJSON.array("tools", in: later) == tools)
                if index == firstAfterSwitch {
                    // The system prompt is rebuilt in the new language each turn (the reset reason "system prompt changed");
                    // everything replayed from storage after it is byte-identical to what was sent before the switch.
                    let before = try WireJSON.elements("messages", in: earlier)
                    let after = try WireJSON.elements("messages", in: later)
                    #expect(before.first != after.first)
                    #expect(Array(after.dropFirst().prefix(before.count - 1)) == Array(before.dropFirst()))
                } else {
                    #expect(try WireJSON.continues(earlier, into: later), "request \(index - 1) is not a byte prefix of request \(index)")
                }
            }
            Self.expectModelOutputStoredOnlyWhereItDiffers(h.session)

            let expectedTexts: [PromptCacheResetReason: String] = [
                .modelChanged: "推理缓存已失效：换了模型。",
                .toolsChanged: "推理缓存已失效：可用的工具有变化。",
                .contextTrimmed: "推理缓存已失效：对话太长，较早的内容没有发送。",
                .earlierMessagesChanged: "推理缓存已失效：前面的消息有改动。",
                .systemPromptChanged: "推理缓存已失效：系统提示有变化。",
                .other: "推理缓存已失效。",
            ]
            for (reason, text) in expectedTexts { #expect(reason.hintText == text) }
        }
    }

    @Test @MainActor
    func `ten turns with Dynamic System Info on keep every request a byte prefix of the next, across a relaunch, and add no hint`() async throws {
        try await Harness.run(tools: PromptCacheTools.all, dynamicInfo: true, requiresConfirmation: true) { h in
            let turns = try await Self.tenTurns(h) { h.relaunch() }
            #expect(h.hints.isEmpty)
            let requests = turns.flatMap { $0 }
            #expect(turns.count == 10 && requests.count == 17)
            let first = String(decoding: requests[0].wire, as: UTF8.self)
            #expect(first.contains("Current context:") && first.contains("Current Time: "), "Dynamic System Info is not in the request")
            for index in requests.indices.dropFirst() {
                #expect(try WireJSON.continues(requests[index - 1].wire, into: requests[index].wire), "request \(index - 1) is not a byte prefix of request \(index)")
            }
            Self.expectModelOutputStoredOnlyWhereItDiffers(h.session)
        }
    }

    /// Ten turns covering a user image, a tool image, parallel calls with an empty output, a denial, a failure, an unknown
    /// tool and reasoning. `midway` runs after the fifth turn.
    @MainActor
    private static func tenTurns(_ h: Harness, midway: () -> Void) async throws -> [[Harness.Request]] {
        var turns: [[Harness.Request]] = []
        turns.append(try await h.send("What is in this picture?", attachments: [ConvTest.imageAttachment()], replies: [
            [.reasoning("A small colored square."), .text("A colored square.")],
        ]))
        turns.append(try await h.send("Look up the weather in Kyoto.", replies: [
            [.tool(ToolRequest(id: "call_kyoto", name: "lookup", args: #"{"query":"Kyoto","reason":"Check the weather"}"#, extraFields: Self.signature))],
            [.text("Sunny in Kyoto.")],
        ]))
        turns.append(try await h.send("Take a snapshot.", replies: [
            [.tool(ToolRequest(id: "call_snapshot", name: "snapshot", args: "{}"))],
            [.text("Here is the snapshot.")],
        ]))
        turns.append(try await h.send("Compare Kyoto and Osaka, then ping.", replies: [
            [
                .reasoning("Two lookups and a ping."), .text("Checking both."),
                .tool(ToolRequest(id: "call_a", name: "lookup", args: #"{"query":"Kyoto"}"#)),
                .tool(ToolRequest(id: "call_b", name: "lookup", args: #"{ "query" : "Osaka" }"#)),
                .tool(ToolRequest(id: "call_c", name: "ping", args: "{}")),
            ],
            [.text("Both are sunny.")],
        ]))
        turns.append(try await h.send("Read my private notes.", replies: [
            [.tool(ToolRequest(id: "call_private", name: "private_notes", args: "{}"))],
            [.text("Understood, I will leave them alone.")],
        ]))
        midway()
        turns.append(try await h.send("Run the broken tool.", replies: [
            [.tool(ToolRequest(id: "call_broken", name: "broken", args: "{}"))],
            [.text("The tool failed.")],
        ]))
        turns.append(try await h.send("Call a tool that does not exist.", replies: [
            [.tool(ToolRequest(id: "call_missing", name: "missing_tool", args: "{}"))],
            [.text("That tool is not available.")],
        ]))
        turns.append(try await h.send("Think it over.", replies: [
            [.reasoning("Weighing the options."), .text("Kyoto first.")],
        ]))
        turns.append(try await h.send("Take another snapshot and look up Nara.", replies: [
            [
                .tool(ToolRequest(id: "call_snapshot_2", name: "snapshot", args: "{}")),
                .tool(ToolRequest(id: "call_nara", name: "lookup", args: #"{"query":"Nara"}"#)),
            ],
            [.text("Here are both.")],
        ]))
        turns.append(try await h.send("Thanks.", replies: [[.text("You are welcome.")]]))
        return turns
    }

    /// A call that succeeded with output replays its displayed text, so only the others store what the model received.
    @MainActor
    private static func expectModelOutputStoredOnlyWhereItDiffers(_ session: ConversationSession) {
        var stored: [String: Bool] = [:]
        for row in session.messages where row.role == .toolHint {
            guard let call = session.decodeToolRequestFromToolMessage(row) else { continue }
            let metadata = row.metadata.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
            stored[call.id] = metadata["model_output"] != nil
        }
        let withOutput = ["call_c", "call_private", "call_broken", "call_missing"]
        let withoutOutput = ["call_kyoto", "call_snapshot", "call_a", "call_b", "call_snapshot_2", "call_nara"]
        #expect(stored.count == withOutput.count + withoutOutput.count)
        for id in withOutput { #expect(stored[id] == true, "\(id) should store model_output") }
        for id in withoutOutput { #expect(stored[id] == false, "\(id) should not store model_output") }
    }

    // MARK: 2. One hint per reason

    @Test @MainActor
    func `switching the model adds one model hint before the reply and none on the next turn`() async throws {
        try await Harness.run { h in
            let other = Harness.makeModel(identifier: "unit/cache-model-b")
            ModelManager.shared.insertCloudModel(other)
            defer { ModelManager.shared.removeCloudModel(identifier: other.id) }
            try await h.send("Hello.")
            try await h.send("Hello again.", model: other.id)
            h.expectHints([Self.modelChanged], lastAfter: "Hello again.")
            try await h.send("Once more.", model: other.id)
            #expect(h.hints == [Self.modelChanged])
        }
    }

    @Test @MainActor
    func `changing the available tools adds one tools hint before the reply and none on the next turn`() async throws {
        try await Harness.run(tools: [PromptCacheTools.lookup]) { h in
            try await h.send("Hello.")
            h.tools.value = [PromptCacheTools.lookup, PromptCacheTools.ping]
            try await h.send("Hello again.")
            h.expectHints([Self.toolsChanged], lastAfter: "Hello again.")
            try await h.send("Once more.")
            #expect(h.hints == [Self.toolsChanged])
        }
    }

    @Test @MainActor
    func `editing an earlier message adds one hint and none on the next turn`() async throws {
        try await Harness.run { h in
            try await h.send("First question.")
            try await h.send("Second question.")
            let first = try #require(h.session.messages.first { $0.role == .user })
            h.session.update(messageIdentifier: first.objectId, content: "First question, edited.")
            try await ConvTest.waitUntil { first.document == "First question, edited." }
            try await h.send("Third question.")
            h.expectHints([Self.earlierMessagesChanged], lastAfter: "Third question.")
            try await h.send("Fourth question.")
            #expect(h.hints == [Self.earlierMessagesChanged])
        }
    }

    @Test @MainActor
    func `changing the system prompt adds one hint and none on the next turn`() async throws {
        try await Harness.run(dynamicInfo: true) { h in
            try await h.send("Hello.")
            ModelManager.shared.includeDynamicSystemInfo = false
            try await h.send("Hello again.")
            h.expectHints([Self.systemPromptChanged], lastAfter: "Hello again.")
            try await h.send("Once more.")
            #expect(h.hints == [Self.systemPromptChanged])
        }
    }

    @Test @MainActor
    func `switching the app language with Dynamic System Info on adds one hint, as the system prompt and the earlier time labels change together`() async throws {
        try await Harness.run(dynamicInfo: true) { h in
            defer { AppLanguage.use(nil) }
            let before = try #require(try await h.send("Hello.").first)
            AppLanguage.use("zh-Hans")
            #expect(ConversationSystemPromptBuilder.messageTimestampContext("now") == "当前时间：now", "the language switch did not take effect: \(AppLanguage.diagnostics)")
            let zhHint = PromptCacheResetReason.systemPromptChanged.hintText
            #expect(zhHint == "推理缓存已失效：系统提示有变化。")

            // Without a relaunch in between (the app relaunches on a language switch, and the first request after a launch
            // is never compared), the switch is one reset: the system prompt changed, and with it the localized
            // "Current Time:" label of every earlier user message. That label is a known limitation and stays as is.
            let after = try #require(try await h.send("你好。").first)
            h.expectHints([zhHint], lastAfter: "你好。")
            let beforeMessages = try WireJSON.elements("messages", in: before.wire).map { String(decoding: $0, as: UTF8.self) }
            let afterMessages = try WireJSON.elements("messages", in: after.wire).map { String(decoding: $0, as: UTF8.self) }
            #expect(beforeMessages.contains { $0.contains("Current Time: ") && $0.contains("Hello.") })
            #expect(afterMessages.contains { $0.contains("当前时间：") && $0.contains("Hello.") })

            try await h.send("再见。")
            #expect(h.hints == [zhHint])
        }
    }

    @Test @MainActor
    func `changing request settings adds one general hint and none on the next turn`() async throws {
        try await Harness.run { h in
            try await h.send("Hello.")
            ModelManager.shared.editCloudModel(identifier: h.modelID) { $0.update(\.bodyFields, to: #"{"temperature":0.2}"#) }
            try await h.send("Hello again.")
            h.expectHints([Self.other], lastAfter: "Hello again.")
            try await h.send("Once more.")
            #expect(h.hints == [Self.other])
        }
    }

    @Test @MainActor
    func `models other than cloud models never get a hint`() async throws {
        try await Harness.run { h in
            try await h.send("Hello.", tools: false, model: "unit-test-local-model")
            try await h.send("Hello again.", tools: false, model: "unit-test-other-local-model")
            #expect(h.hints.isEmpty && h.requests.count == 2)
        }
    }

    // MARK: 3. Retry and edit-and-resend

    @Test @MainActor
    func `retrying or editing and resending the last message adds no hint`() async throws {
        try await Harness.run(tools: [PromptCacheTools.lookup], dynamicInfo: true) { h in
            try await h.send("Plan a day in Kyoto.", replies: [[.text("Visit the temples.")]])
            let original = try await h.send("Check the weather first.", replies: [
                [.tool(ToolRequest(id: "call_weather", name: "lookup", args: #"{"query":"Kyoto"}"#))],
                [.text("Sunny.")],
            ])
            let retried = try await h.retry(try #require(h.session.messages.last { $0.role == .assistant }), replies: [
                [.tool(ToolRequest(id: "call_weather_2", name: "lookup", args: #"{"query":"Kyoto"}"#))],
                [.text("Still sunny.")],
            ])
            #expect(h.hints.isEmpty)
            // Without the retry rule this would count as a reset: the last request, with the old tool round, does not start the retried one.
            #expect(try !WireJSON.continues(#require(original.last).wire, into: #require(retried.first).wire))

            let lastUser = try #require(h.session.messages.last { $0.role == .user })
            try await h.editAndResend(lastUser, as: "Check the weather in Osaka first.", replies: [[.text("Cloudy in Osaka.")]])
            #expect(h.hints.isEmpty && !h.session.resendsLastMessageOnNextSend)
            try await h.send("Thanks.")
            #expect(h.hints.isEmpty)

            // Retrying an earlier reply drops the turns after it, so that one is a reset.
            try await h.retry(try #require(h.session.messages.first { $0.role == .assistant }), replies: [[.text("Visit the gardens.")]])
            #expect(h.hints == [Self.earlierMessagesChanged])
        }
    }

    // MARK: 4. The hint row is never sent

    @Test @MainActor
    func `hint rows are never part of a request`() async throws {
        try await Harness.run(tools: [PromptCacheTools.lookup]) { h in
            try await h.send("Hello.")
            h.tools.value = [PromptCacheTools.lookup, PromptCacheTools.ping]
            try await h.send("Look something up.", replies: [
                [.tool(ToolRequest(id: "call_1", name: "lookup", args: #"{"query":"tea"}"#))],
                [.text("Found it.")],
            ])
            try await h.send("Thanks.")
            #expect(h.hints == [Self.toolsChanged])
            for request in h.requests { #expect(!String(decoding: request.wire, as: UTF8.self).contains("Inference cache reset")) }
            let replayMessages = await ConvTest.replay(h.session)
            let replayed = try JSONEncoder().encode(replayMessages)
            #expect(!String(decoding: replayed, as: UTF8.self).contains("Inference cache reset"))
        }
    }

    // MARK: 5. Trimming cuts once and reuses the cut

    @Test @MainActor
    func `trimming cuts to about 70 percent once, reuses the cut and its note, and hints once per cut`() async throws {
        try await Harness.run(context: .short_4k, capabilities: []) { h in
            let target = Int(Double(ModelContextLength.short_4k.rawValue) * ContextCut.targetRatio)
            try await h.send(Self.long("Topic A"), tools: false, replies: [[.text(Self.long("Answer A"))]])
            try await h.send(Self.long("Topic B"), tools: false, replies: [[.text(Self.long("Answer B"))]])
            #expect(h.hints.isEmpty)

            let firstCut = try #require(try await h.send(Self.long("Topic C"), tools: false, replies: [[.text("Short answer C.")]]).first)
            h.expectHints([Self.contextTrimmed], lastAfter: Self.long("Topic C"))
            let note = try #require(Self.note(in: firstCut.body))
            #expect(note.hasPrefix(ContextCut.notePrefix) && note.contains("user: Topic A") && note.contains("assistant: Answer A") && note.contains("user: Topic B"))
            #expect(try await Self.estimate(withoutNote: firstCut.body) <= target)

            let reused = try await h.send("Short question D.", tools: false, replies: [[.text("Short answer D.")]])
            let reusedAgain = try await h.send(Self.long("Topic E"), tools: false, replies: [[.text(Self.long("Answer E"))]])
            #expect(h.hints == [Self.contextTrimmed])
            for request in reused + reusedAgain { #expect(Self.note(in: request.body) == note) }
            #expect(try WireJSON.continues(firstCut.wire, into: #require(reused.first).wire))
            #expect(try WireJSON.continues(#require(reused.first).wire, into: #require(reusedAgain.first).wire))

            let secondCut = try #require(try await h.send("Short question F.", tools: false, replies: [[.text("Short answer F.")]]).first)
            h.expectHints([Self.contextTrimmed, Self.contextTrimmed], lastAfter: "Short question F.")
            let secondNote = try #require(Self.note(in: secondCut.body))
            #expect(secondNote != note && secondNote.contains("assistant: Answer B"))
            #expect(try await Self.estimate(withoutNote: secondCut.body) <= target)
            #expect(try !WireJSON.continues(#require(reusedAgain.first).wire, into: secondCut.wire))

            let afterSecond = try #require(try await h.send("Short question G.", tools: false, replies: [[.text("Short answer G.")]]).first)
            #expect(h.hints == [Self.contextTrimmed, Self.contextTrimmed])
            #expect(try WireJSON.continues(secondCut.wire, into: afterSecond.wire))
        }
    }

    @Test @MainActor
    func `trimming during a tool round leaves out only earlier turns and never a call whose result is sent`() async throws {
        try await Harness.run(context: .short_4k, capabilities: [], tools: [PromptCacheTools.report]) { h in
            let target = Int(Double(ModelContextLength.short_4k.rawValue) * ContextCut.targetRatio)
            try await h.send(Self.long("Topic A"), replies: [[.text(Self.long("Answer A"))]])
            let round = try await h.send("Look up the full report.", replies: [
                [.tool(ToolRequest(id: "call_report", name: "report", args: "{}"))],
                [.text("Done.")],
            ])
            try #require(round.count == 2)
            #expect(Self.note(in: round[0].body) == nil)
            let followUp = round[1]
            #expect(h.hints == [Self.contextTrimmed])
            // The current turn alone is over 70% of the context, so all of the earlier turn is left out and nothing more.
            #expect(try await Self.estimate(withoutNote: followUp.body) > target)
            let sent = String(decoding: followUp.wire, as: UTF8.self)
            #expect(!sent.contains("Topic A\\nword") && !sent.contains("Answer A\\nword"))
            #expect(sent.contains("Look up the full report.") && sent.contains("Full report."))
            #expect(followUp.body.messages.contains { if case let .assistant(_, calls, _) = $0 { calls?.contains { $0.id == "call_report" } == true } else { false } })

            let next = try #require(try await h.send("Thanks.", replies: [[.text("You are welcome.")]]).first)
            #expect(h.hints == [Self.contextTrimmed])
            #expect(try WireJSON.continues(followUp.wire, into: next.wire))
            for request in h.requests { #expect(Self.orphanToolResults(in: request.body).isEmpty) }
        }
    }

    @Test @MainActor
    func `a tool result over the context in the first turn is sent whole, since there is nothing earlier to leave out`() async throws {
        try await Harness.run(context: .short_4k, capabilities: [], tools: [PromptCacheTools.hugeReport]) { h in
            let round = try await h.send("Look up the full report.", replies: [
                [.tool(ToolRequest(id: "call_huge", name: "huge_report", args: "{}"))],
                [.text("Done.")],
            ])
            try #require(round.count == 2)
            #expect(try await Self.estimate(withoutNote: round[1].body) > ModelContextLength.short_4k.rawValue)
            #expect(Self.note(in: round[1].body) == nil && h.hints.isEmpty)
            #expect(h.session.messages.last { $0.role == .assistant }?.document == "Done.")
        }
    }

    @Test @MainActor
    func `a large attachment in the current turn is kept and earlier turns are left out instead`() async throws {
        try await Harness.run(context: .short_4k, capabilities: []) { h in
            let target = Int(Double(ModelContextLength.short_4k.rawValue) * ContextCut.targetRatio)
            try await h.send(Self.long("Topic A"), tools: false, replies: [[.text(Self.long("Answer A"))]])
            let file = RichEditorView.Object.Attachment(
                type: .text, name: "report.txt", previewImage: .init(), imageRepresentation: .init(),
                textRepresentation: "Quarterly report.\n" + String(repeating: "word ", count: 3000), storageSuffix: UUID().uuidString,
            )
            let request = try #require(try await h.send("Summarize the attached file.", attachments: [file], tools: false, replies: [[.text("A summary.")]]).first)
            h.expectHints([Self.contextTrimmed], lastAfter: "Summarize the attached file.")
            #expect(try await Self.estimate(withoutNote: request.body) > target)
            let sent = String(decoding: request.wire, as: UTF8.self)
            #expect(sent.contains("[report.txt]") && sent.contains("Quarterly report.") && sent.contains("Summarize the attached file."))
            #expect(!sent.contains("Topic A\\nword") && !sent.contains("Answer A\\nword"))
        }
    }

    @Test @MainActor
    func `a left-out message that is edited or deleted makes a new cut instead of reusing the old one`() async throws {
        try await Harness.run(context: .short_4k, capabilities: []) { h in
            try await h.send(Self.long("Topic A"), tools: false, replies: [[.text(Self.long("Answer A"))]])
            try await h.send(Self.long("Topic B"), tools: false, replies: [[.text(Self.long("Answer B"))]])
            let firstCut = try #require(try await h.send(Self.long("Topic C"), tools: false, replies: [[.text("Short answer C.")]]).first)
            #expect(h.hints == [Self.contextTrimmed])
            #expect(try #require(Self.note(in: firstCut.body)).contains("user: Topic B"))

            let topicA = try #require(h.session.messages.first { $0.role == .user && $0.document.hasPrefix("Topic A") })
            h.session.update(messageIdentifier: topicA.objectId, content: Self.long("Topic A, edited"))
            try await ConvTest.waitUntil { topicA.document.hasPrefix("Topic A, edited") }
            let afterEdit = try #require(try await h.send("Short question D.", tools: false, replies: [[.text("Short answer D.")]]).first)
            h.expectHints([Self.contextTrimmed, Self.contextTrimmed], lastAfter: "Short question D.")
            #expect(try #require(Self.note(in: afterEdit.body)).contains("user: Topic A, edited"))
            let afterEditNext = try #require(try await h.send("Short question E.", tools: false, replies: [[.text("Short answer E.")]]).first)
            #expect(h.hints.count == 2)
            #expect(try WireJSON.continues(afterEdit.wire, into: afterEditNext.wire))

            let topicB = try #require(h.session.messages.first { $0.role == .user && $0.document.hasPrefix("Topic B") })
            h.session.delete(messageIdentifier: topicB.objectId)
            try await ConvTest.waitUntil { !h.session.messages.contains { $0.document.hasPrefix("Topic B") } }
            let afterDelete = try #require(try await h.send("Short question F.", tools: false, replies: [[.text("Short answer F.")]]).first)
            #expect(h.hints.count == 3)
            #expect(!String(decoding: afterDelete.wire, as: UTF8.self).contains("Topic B"))
            let afterDeleteNext = try #require(try await h.send("Short question G.", tools: false, replies: [[.text("Short answer G.")]]).first)
            #expect(h.hints.count == 3)
            #expect(try WireJSON.continues(afterDelete.wire, into: afterDeleteNext.wire))
            for request in h.requests { #expect(Self.orphanToolResults(in: request.body).isEmpty) }
        }
    }

    // MARK: 6. Images go out as stored

    @Test @MainActor
    func `images are sent as the stored bytes with their real type, live and on replay`() async throws {
        try await Harness.run(tools: [PromptCacheTools.snapshot]) { h in
            // What the composer stores for a picture with transparency, a TIFF, and a UIKit PNG that never went through the composer.
            let png = try #require(Self.composerPNGAttachment())
            let tiff = Self.tiffAttachment()
            let unprocessed = ConvTest.imageAttachment()
            let first = try await h.send("What are these?", attachments: [png, tiff, unprocessed], replies: [[.text("Three pictures.")]])
            let userRow = try #require(h.session.messages.first { $0.role == .user })
            let stored = h.session.attachments(for: userRow.objectId).map(\.imageRepresentation)
            try #require(stored.count == 3)
            #expect(stored[0] == png.imageRepresentation && ImageAttachmentProcessor.sendableMimeType(of: stored[0]) == "image/png")
            #expect(ImageAttachmentProcessor.sendableMimeType(of: stored[1]) != nil && stored[1] != tiff.imageRepresentation)
            #expect(stored.allSatisfy(ImageAttachmentProcessor.isSendableAsStored))
            let userURLs = stored.map(Self.dataURL)
            #expect(try WireJSON.imageURLs(in: #require(first.first).wire) == userURLs)

            let snapshotTurn = try await h.send("Take a snapshot.", replies: [
                [.tool(ToolRequest(id: "call_snapshot", name: "snapshot", args: "{}"))],
                [.text("Here it is.")],
            ])
            let holder = try #require(h.session.messages.last { $0.role == .user && h.session.isAttachmentHolder($0) })
            let toolImage = try #require(h.session.attachments(for: holder.objectId).first?.imageRepresentation)
            #expect(ImageAttachmentProcessor.sendableMimeType(of: toolImage) == "image/jpeg" && toolImage != PromptCacheTools.wideImage)
            #expect(UIImage(data: toolImage).map { max($0.size.width, $0.size.height) } == CGFloat(ImageAttachmentProcessor.maxPixelSize))
            #expect(try WireJSON.imageURLs(in: #require(snapshotTurn.last).wire) == userURLs + [Self.dataURL(toolImage)])

            let replay = try await h.send("Thanks.", replies: [[.text("You are welcome.")]])
            #expect(try WireJSON.imageURLs(in: #require(replay.first).wire) == userURLs + [Self.dataURL(toolImage)])
            #expect(ImageAttachmentProcessor.isSendableAsStored(toolImage))
        }
    }

    @Test @MainActor
    func `a camera photo with location and camera metadata is never sent as stored, and goes out as the same clean bytes every turn`() async throws {
        try await Harness.run { h in
            let photo = try #require(Self.cameraPhoto())
            #expect(Self.imageProperties(photo)?[kCGImagePropertyGPSDictionary] != nil)
            #expect(!ImageAttachmentProcessor.isSendableAsStored(photo))

            // A row from before pictures were cleaned when added still holds the photo as it was taken.
            let old = ConvTest.append(h.session, .user, "An old photo.")
            h.session.addAttachments([.init(type: .image, name: "IMG_0001.JPG", previewImage: photo, imageRepresentation: photo, textRepresentation: "", storageSuffix: UUID().uuidString)], to: old)
            ConvTest.append(h.session, .assistant, "A nice photo.")
            h.session.save()

            let first = try #require(try await h.send("Where was it taken?").first)
            let second = try #require(try await h.send("And when?").first)
            let firstURLs = try WireJSON.imageURLs(in: first.wire)
            try #require(firstURLs.count == 1)
            #expect(try WireJSON.imageURLs(in: second.wire) == firstURLs)
            #expect(try WireJSON.continues(first.wire, into: second.wire) && h.hints.isEmpty)
            #expect(firstURLs[0].hasPrefix("data:image/png;base64,"))
            let sentBytes = try #require(Data(base64Encoded: String(firstURLs[0].dropFirst("data:image/png;base64,".count))))
            #expect(sentBytes != photo)
            let sentProperties = try #require(Self.imageProperties(sentBytes))
            #expect(sentProperties[kCGImagePropertyGPSDictionary] == nil && sentProperties[kCGImagePropertyTIFFDictionary] == nil)
            #expect((sentProperties[kCGImagePropertyExifDictionary] as? [CFString: Any])?[kCGImagePropertyExifDateTimeOriginal] == nil)
            #expect(ImageAttachmentProcessor.sendablePayload(for: photo)?.data == sentBytes)

            // Sent now, the same photo is cleaned once when stored, and the request carries the stored bytes.
            let fresh = RichEditorView.Object.Attachment(type: .image, name: "IMG_0002.JPG", previewImage: photo, imageRepresentation: photo, textRepresentation: "", storageSuffix: UUID().uuidString)
            let live = try #require(try await h.send("And this one?", attachments: [fresh]).first)
            let row = try #require(h.session.messages.last { $0.role == .user && $0.document == "And this one?" })
            let stored = try #require(h.session.attachments(for: row.objectId).first?.imageRepresentation)
            #expect(stored != photo && ImageAttachmentProcessor.isSendableAsStored(stored))
            #expect(try WireJSON.imageURLs(in: live.wire) == firstURLs + [Self.dataURL(stored)])
        }
    }

    // MARK: Helpers

    private static let modelChanged = "Inference cache reset: the model changed."
    private static let toolsChanged = "Inference cache reset: the available tools changed."
    private static let contextTrimmed = "Inference cache reset: earlier messages were left out to fit the context length."
    private static let earlierMessagesChanged = "Inference cache reset: earlier messages changed."
    private static let systemPromptChanged = "Inference cache reset: the system prompt changed."
    private static let other = "Inference cache reset."
    private static let signature: [String: AnyCodingValue] = ["extra_content": ["google": ["thought_signature": "c2lnbmF0dXJlLzE="]]]

    private static func long(_ firstLine: String) -> String { firstLine + "\n" + String(repeating: "word ", count: 1100) }

    /// Tool results whose call is not in an earlier assistant message of the same request.
    private static func orphanToolResults(in body: ChatRequestBody) -> [String] {
        var calls: Set<String> = []
        var orphans: [String] = []
        for message in body.messages {
            switch message {
            case let .assistant(_, toolCalls, _): toolCalls?.forEach { calls.insert($0.id) }
            case let .tool(_, toolCallID): if !calls.contains(toolCallID) { orphans.append(toolCallID) }
            default: break
            }
        }
        return orphans
    }

    private static func imageProperties(_ data: Data) -> [CFString: Any]? {
        CGImageSourceCreateWithData(data as CFData, nil).flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [CFString: Any] }
    }

    /// A JPEG the way a camera writes it: location, camera make and model, and the time it was taken.
    private static func cameraPhoto() -> Data? {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 48), format: format).image { context in
            UIColor.systemOrange.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 64, height: 48))
            UIColor.systemBlue.setFill()
            context.fill(CGRect(x: 8, y: 8, width: 24, height: 16))
        }
        let output = NSMutableData()
        guard let cgImage = image.cgImage, let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        let properties: [CFString: Any] = [
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 35.01, kCGImagePropertyGPSLatitudeRef: "N", kCGImagePropertyGPSLongitude: 135.77, kCGImagePropertyGPSLongitudeRef: "E"],
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "Apple", kCGImagePropertyTIFFModel: "iPhone"],
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: "2026:12:01 10:00:00"],
        ]
        CGImageDestinationAddImage(destination, cgImage, properties as CFDictionary)
        return CGImageDestinationFinalize(destination) ? output as Data : nil
    }

    private static func dataURL(_ data: Data) -> String { "data:\(ImageAttachmentProcessor.sendableMimeType(of: data) ?? "?");base64,\(data.base64EncodedString())" }

    private static func note(in body: ChatRequestBody) -> String? {
        body.messages.lazy.compactMap { message -> String? in
            guard case let .system(.text(text), _) = message, text.hasPrefix(ContextCut.notePrefix) else { return nil }
            return text
        }.first
    }

    private static func estimate(withoutNote body: ChatRequestBody) async throws -> Int {
        let messages = body.messages.filter {
            guard case let .system(.text(text), _) = $0 else { return true }
            return !text.hasPrefix(ContextCut.notePrefix)
        }
        let tools = body.tools ?? []
        return try await ConvTest.runOffMain { ModelManager.shared.calculateEstimateTokensUsingCommonEncoder(input: messages, tools: tools, includingReasoning: false) }
    }

    /// A picture with a transparent corner as the composer stores it: through `ImageAttachmentProcessor`, which keeps it a PNG.
    private static func composerPNGAttachment() -> RichEditorView.Object.Attachment? {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        let image = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 30), format: format).image { context in
            UIColor.systemPink.setFill()
            context.fill(CGRect(x: 10, y: 0, width: 30, height: 30))
        }
        guard let raw = image.pngData(), let processed = ImageAttachmentProcessor.process(data: raw), processed.fileExtension == "png" else { return nil }
        return .init(type: .image, name: "cutout.png", previewImage: processed.data, imageRepresentation: processed.data, textRepresentation: "", storageSuffix: UUID().uuidString)
    }

    private static func tiffAttachment() -> RichEditorView.Object.Attachment {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 30), format: format).image { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 40, height: 30))
        }
        let output = NSMutableData()
        if let cgImage = image.cgImage, let destination = CGImageDestinationCreateWithData(output, UTType.tiff.identifier as CFString, 1, nil) {
            CGImageDestinationAddImage(destination, cgImage, nil)
            CGImageDestinationFinalize(destination)
        }
        let data = output as Data
        return .init(type: .image, name: "square.tiff", previewImage: data, imageRepresentation: data, textRepresentation: "", storageSuffix: UUID().uuidString)
    }
}

// MARK: - Harness

/// Runs real turns through `ConversationSession.doInfere` against a registered cloud model whose replies are scripted.
/// Each request is encoded by `RemoteCompletionsChatClient` the way `streamingChat` sends it (`resolve`, then `makeURLRequest`).
@MainActor
final class PromptCacheHarness {
    struct Request {
        let body: ChatRequestBody
        let wire: Data
    }

    final class Replies: @unchecked Sendable {
        private let lock = NSLock()
        private var queue: [[ChatResponseChunk]] = []
        func add(_ replies: [[ChatResponseChunk]]) { lock.withLock { queue += replies } }
        func next() -> [ChatResponseChunk] { lock.withLock { queue.isEmpty ? [.text("OK")] : queue.removeFirst() } }
        var isEmpty: Bool { lock.withLock { queue.isEmpty } }
    }

    final class Tools: @unchecked Sendable {
        private let lock = NSLock()
        private var current: [any ModelTool]
        init(_ tools: [any ModelTool]) { current = tools }
        var value: [any ModelTool] {
            get { lock.withLock { current } }
            set { lock.withLock { current = newValue } }
        }
    }

    let conversationID: Conversation.ID
    let modelID: ModelManager.ModelIdentifier
    let replies: Replies
    let tools: Tools
    let service: ChatServiceSpy
    private(set) var session: ConversationSession
    private(set) var requests: [Request] = []
    private var approvals: AnyCancellable?

    private init(conversationID: Conversation.ID, session: ConversationSession, modelID: ModelManager.ModelIdentifier, tools: Tools) {
        self.conversationID = conversationID
        self.session = session
        self.modelID = modelID
        self.tools = tools
        let replies = Replies()
        self.replies = replies
        service = ChatServiceSpy(streamHandler: { _ in AnyAsyncSequence(makeResponseStream(replies.next())) })
        denyApprovals()
    }

    static func makeModel(identifier: String = "unit/cache-model", context: ModelContextLength = .medium_64k, capabilities: Set<ModelCapabilities> = [.tool, .visual, .preservedThinking]) -> CloudModel {
        CloudModel(
            deviceId: Storage.deviceId, model_identifier: identifier, endpoint: "https://example.invalid/v1/chat/completions", token: "sk-unit-test",
            context: context, capabilities: capabilities, response_format: .chatCompletions,
        )
    }

    static func run(
        context: ModelContextLength = .medium_64k,
        capabilities: Set<ModelCapabilities> = [.tool, .visual, .preservedThinking],
        tools: [any ModelTool] = [],
        dynamicInfo: Bool = false,
        requiresConfirmation: Bool = false,
        _ body: @MainActor (PromptCacheHarness) async throws -> Void,
    ) async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        let manager = ModelManager.shared
        let model = makeModel(context: context, capabilities: capabilities.union(tools.isEmpty ? [] : [.tool]))
        manager.insertCloudModel(model)
        let toolBox = Tools(tools)
        let originalDynamicInfo = manager.includeDynamicSystemInfo
        let originalConfirmation = ModelToolAuthorization.requiresConfirmation
        manager.includeDynamicSystemInfo = dynamicInfo
        ModelToolAuthorization.requiresConfirmation = requiresConfirmation
        ModelToolsManager.shared.toolSetProvider = { ModelToolSet(tools: toolBox.value) }
        defer {
            ModelToolsManager.shared.toolSetProvider = nil
            ModelToolAuthorization.requiresConfirmation = originalConfirmation
            manager.includeDynamicSystemInfo = originalDynamicInfo
            manager.removeCloudModel(identifier: model.id)
        }
        try await ConvTest.withSession(modelID: model.id, shouldAutoRename: false, setChatModel: true) { conversation, session in
            let harness = PromptCacheHarness(conversationID: conversation.id, session: session, modelID: model.id, tools: toolBox)
            try await ConvTest.withChatService(harness.service) { try await body(harness) }
        }
    }

    var hints: [String] { session.messages.filter { $0.role == .hint }.map(\.document) }

    /// Checks the hints so far, and that the last one sits after the user message `userText` and before its reply.
    func expectHints(_ expected: [String], lastAfter userText: String) {
        #expect(hints == expected)
        let rows = session.messages
        guard let hintIndex = rows.lastIndex(where: { $0.role == .hint }),
              let userIndex = rows.lastIndex(where: { $0.role == .user && $0.document == userText }),
              let replyIndex = rows[userIndex...].firstIndex(where: { $0.role == .assistant })
        else {
            Issue.record("expected a hint, the user message and its reply")
            return
        }
        #expect(userIndex < hintIndex && hintIndex < replyIndex)
    }

    @discardableResult
    func send(
        _ text: String, attachments: [RichEditorView.Object.Attachment] = [], tools useTools: Bool = true,
        model: ModelManager.ModelIdentifier? = nil, replies scripted: [[ChatResponseChunk]] = [[.text("OK")]],
    ) async throws -> [Request] {
        let modelID = model ?? self.modelID
        session.models.chat = modelID
        replies.add(scripted)
        let finished = ConvTest.Flag()
        session.doInfere(modelID: modelID, inputObject: .init(text: text, attachments: attachments, options: [.tools: .bool(useTools)])) { finished.value = true }
        try await ConvTest.waitUntil(timeout: .seconds(60)) { finished.value }
        return try collect(modelID: modelID)
    }

    /// Retry from the message menu. It sends with the composer's current options, so tools stay on here.
    @discardableResult
    func retry(_ reply: Message, replies scripted: [[ChatResponseChunk]]) async throws -> [Request] {
        let before = service.receivedBodies.count
        replies.add(scripted)
        ConversationManager.shared.setRichEditorObject(identifier: conversationID, .init(options: [.tools: .bool(true)]))
        defer { ConversationManager.shared.setRichEditorObject(identifier: conversationID, nil) }
        session.retry(byClearAfter: reply.objectId)
        try await ConvTest.waitUntil(timeout: .seconds(60)) { self.service.receivedBodies.count > before && self.replies.isEmpty && self.session.currentTask == nil }
        return try collect(modelID: modelID)
    }

    /// What Redo (Edit) does with the last user message, followed by sending the edited text.
    @discardableResult
    func editAndResend(_ userMessage: Message, as text: String, replies scripted: [[ChatResponseChunk]]) async throws -> [Request] {
        session.noteResending(userMessage.objectId)
        let deleted = ConvTest.Flag()
        session.deleteCurrentAndAfter(messageIdentifier: userMessage.objectId) { deleted.value = true }
        try await ConvTest.waitUntil { deleted.value }
        return try await send(text, replies: scripted)
    }

    /// The app quit and opened again: a fresh session read from storage, with nothing kept in memory.
    func relaunch() {
        ConversationSessionManager.shared.invalidateSession(for: conversationID)
        session = ConversationSessionManager.shared.session(for: conversationID)
        session.models.chat = modelID
        denyApprovals()
    }

    private func denyApprovals() {
        let gate = session.toolApprovalGate
        approvals = gate.pendingRequest.compactMap { $0 }.sink { gate.resolve($0.id, with: .deny) }
    }

    private func collect(modelID: ModelManager.ModelIdentifier) throws -> [Request] {
        #expect(replies.isEmpty, "a scripted reply was never requested")
        let bodies = service.receivedBodies.dropFirst(requests.count)
        let encoded = try bodies.map { Request(body: $0, wire: try Self.wire($0, modelID: modelID)) }
        requests += encoded
        return encoded
    }

    private static func wire(_ body: ChatRequestBody, modelID: ModelManager.ModelIdentifier) throws -> Data {
        let manager = ModelManager.shared
        guard let model = manager.cloudModel(identifier: modelID) else { return Data() }
        let client = RemoteCompletionsChatClient(
            model: model.model_identifier, baseURL: "https://example.invalid", path: "/v1/chat/completions", apiKey: model.token,
            additionalHeaders: model.headers, additionalBodyField: manager.modelBodyFields(for: modelID), dependencies: ModelManager.remoteChatClientDependencies,
        )
        return try #require(client.makeURLRequest(body: client.resolve(body: body, stream: true)).httpBody)
    }
}

// MARK: - Tools

/// Tools the scripted model calls: plain text, empty output, an image, one that needs approval, and one that fails.
enum PromptCacheTools {
    final class StubTool: ModelTool, @unchecked Sendable {
        let name: String
        let access: ModelToolAccess
        let run: @Sendable (ModelToolArguments) async throws -> ModelToolOutput

        init(_ name: String, access: ModelToolAccess = .general, run: @escaping @Sendable (ModelToolArguments) async throws -> ModelToolOutput) {
            self.name = name
            self.access = access
            self.run = run
        }

        var definition: ChatRequestBody.Tool {
            .function(name: name, description: "Unit test tool \(name).", parameters: ["type": "object", "properties": ["query": ["type": "string"]], "additionalProperties": false], strict: nil)
        }

        var interfaceName: String { name }
        var interfaceIcon: String { "hammer" }
        func execute(_ arguments: ModelToolArguments, context _: ModelToolContext) async throws -> ModelToolOutput { try await run(arguments) }
    }

    /// A 3000 by 40 opaque PNG of noise, so the stored JPEG at 2048 pixels is smaller than the original.
    static let wideImage: Data = {
        let width = 3000, height = 40
        var state: UInt32 = 0x1234_5678
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for index in stride(from: 0, to: pixels.count, by: 4) {
            for channel in 0 ..< 3 {
                state = state &* 1_664_525 &+ 1_013_904_223
                pixels[index + channel] = UInt8(truncatingIfNeeded: state >> 24)
            }
        }
        let output = NSMutableData()
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let image = CGImage(
                  width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent,
              ),
              let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil)
        else { return Data() }
        CGImageDestinationAddImage(destination, image, nil)
        CGImageDestinationFinalize(destination)
        return output as Data
    }()

    static let lookup = StubTool("lookup") { .init(text: "Result for \($0.string("query") ?? "nothing").") }
    static let ping = StubTool("ping") { _ in .init(text: "") }
    static let snapshot = StubTool("snapshot") { _ in .init(text: "", images: [.init(name: "snapshot.png", data: wideImage, mimeType: "image/png")]) }
    static let privateNotes = StubTool("private_notes", access: .privateData) { _ in .init(text: "Secret notes.") }
    static let report = StubTool("report") { _ in .init(text: "Full report.\n" + String(repeating: "word ", count: 3000)) }
    static let hugeReport = StubTool("huge_report") { _ in .init(text: "Full report.\n" + String(repeating: "word ", count: 5000)) }
    static let broken = StubTool("broken") { _ in throw NSError(domain: "UnitTest", code: 1, userInfo: [NSLocalizedDescriptionKey: "Disk is full."]) }
    static var all: [any ModelTool] { [lookup, ping, snapshot, privateNotes, broken] }
}

// MARK: - Wire bytes

/// Cuts exact byte ranges out of an encoded request body. The body is written with sorted keys, so it reads
/// `{"messages":[…],"model":…,"stream":true,"tools":[…]}`: the keys after "messages" follow the array, which is why a
/// request can only continue an earlier one inside the "messages" array, never as a prefix of the whole body.
enum WireJSON {
    struct Missing: Error {}

    /// The bytes of the top-level array `key`, brackets included.
    static func array(_ key: String, in body: Data) throws -> Data { try scan(key, in: body).array }

    /// The bytes of each element of the top-level array `key`.
    static func elements(_ key: String, in body: Data) throws -> [Data] { try scan(key, in: body).elements }

    /// Whether `earlier`'s messages start `later`'s, byte for byte: the earlier array without its closing bracket
    /// begins the later one and is followed by a comma. Every message is encoded on its own with sorted keys,
    /// so the same message always yields the same bytes, and a changed one shows up as a mismatch.
    static func continues(_ earlier: Data, into later: Data) throws -> Bool {
        let head = try array("messages", in: earlier).dropLast()
        let tail = try array("messages", in: later)
        return tail.count > head.count + 1 && tail.starts(with: head) && tail[tail.startIndex + head.count] == UInt8(ascii: ",")
    }

    static func imageURLs(in body: Data) throws -> [String] {
        let messages = try #require(ConvTest.jsonObject(body)["messages"] as? [[String: Any]])
        return messages.flatMap { message -> [String] in
            guard let parts = message["content"] as? [[String: Any]] else { return [] }
            return parts.compactMap { ($0["image_url"] as? [String: Any])?["url"] as? String }
        }
    }

    private static func scan(_ key: String, in body: Data) throws -> (array: Data, elements: [Data]) {
        let bytes = [UInt8](body)
        let marker = Array("\"\(key)\":[".utf8)
        var depth = 0
        var inString = false
        var escaped = false
        var arrayStart: Int?
        var elementStart = 0
        var elements: [Data] = []
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            if inString {
                if escaped {
                    escaped = false
                } else if byte == UInt8(ascii: "\\") {
                    escaped = true
                } else if byte == UInt8(ascii: "\"") {
                    inString = false
                }
                index += 1
                continue
            }
            if arrayStart == nil, depth == 1, bytes[index...].starts(with: marker) {
                index += marker.count
                arrayStart = index - 1
                elementStart = index
                depth = 2
                continue
            }
            switch byte {
            case UInt8(ascii: "\""):
                inString = true
            case UInt8(ascii: "{"), UInt8(ascii: "["):
                depth += 1
            case UInt8(ascii: "}"), UInt8(ascii: "]"):
                depth -= 1
                if let start = arrayStart, depth == 1 {
                    if index > elementStart { elements.append(Data(bytes[elementStart ..< index])) }
                    return (Data(bytes[start ... index]), elements)
                }
            case UInt8(ascii: ","):
                if arrayStart != nil, depth == 2 {
                    elements.append(Data(bytes[elementStart ..< index]))
                    elementStart = index + 1
                }
            default:
                break
            }
            index += 1
        }
        throw Missing()
    }
}

// MARK: - App language

/// Makes the app's string lookups answer from another language's table, as they do after the app is relaunched in that
/// language. Every `NSBundle` lookup by key for the app bundle is redirected, whichever entry point Foundation uses.
enum AppLanguage {
    nonisolated(unsafe) private static var table: [String: String]?
    nonisolated(unsafe) private static var redirected: [String] = []
    nonisolated(unsafe) private static var hits: [String: Int] = [:]
    private static let lock = NSLock()

    /// Switches to `language` (an .lproj name); nil switches back.
    static func use(_ language: String?) {
        installIfNeeded()
        let url = language.flatMap { Bundle.main.url(forResource: "Localizable", withExtension: "strings", subdirectory: nil, localization: $0) }
        let loaded = url.flatMap { NSDictionary(contentsOf: $0) as? [String: String] }
        lock.withLock { table = loaded }
    }

    /// What the switch found, for a failed expectation.
    static var diagnostics: String {
        lock.withLock { "table entries: \(table?.count ?? -1), redirected: \(redirected), hits: \(hits)" }
    }

    private static func override(_ bundle: AnyObject, _ arguments: [AnyObject?], tableIndex: Int, selector: String, appPath: String) -> AnyObject? {
        guard let key = arguments.first.flatMap({ $0 as? String }), (bundle as? Bundle)?.bundlePath == appPath else { return nil }
        let tableName = arguments[tableIndex] as? String
        guard tableName == nil || tableName == "Localizable" else { return nil }
        return lock.withLock {
            guard let table else { return nil }
            hits[selector, default: 0] += 1
            return table[key].map { $0 as NSString }
        }
    }

    private static func installIfNeeded() {
        guard lock.withLock({ redirected.isEmpty }) else { return }
        let appPath = Bundle.main.bundlePath
        var count: UInt32 = 0
        guard let methods = class_copyMethodList(Bundle.self, &count) else { return }
        defer { free(methods) }
        for index in 0 ..< Int(count) {
            let method = methods[index]
            let name = NSStringFromSelector(method_getName(method))
            guard name.hasPrefix("localizedStringForKey:") || name.hasPrefix("_localizedStringForKey:"),
                  let tableIndex = name.split(separator: ":").firstIndex(of: "table"),
                  let encoding = method_getTypeEncoding(method),
                  redirect(method, name: name, types: String(cString: encoding).filter { !$0.isNumber }, tableIndex: tableIndex, appPath: appPath)
            else { continue }
            lock.withLock { redirected.append(name) }
        }
    }

    /// Replaces one lookup whose arguments are objects (and an optional trailing BOOL); other shapes are left alone.
    private static func redirect(_ method: Method, name: String, types: String, tableIndex: Int, appPath: String) -> Bool {
        let selector = method_getName(method)
        let implementation = method_getImplementation(method)
        let replacement: Any
        switch types {
        case "@@:@@@":
            typealias Original = @convention(c) (AnyObject, Selector, AnyObject?, AnyObject?, AnyObject?) -> AnyObject?
            let original = unsafeBitCast(implementation, to: Original.self)
            let block: @convention(block) (AnyObject, AnyObject?, AnyObject?, AnyObject?) -> AnyObject? = { bundle, a, b, c in
                override(bundle, [a, b, c], tableIndex: tableIndex, selector: name, appPath: appPath) ?? original(bundle, selector, a, b, c)
            }
            replacement = block
        case "@@:@@@@":
            typealias Original = @convention(c) (AnyObject, Selector, AnyObject?, AnyObject?, AnyObject?, AnyObject?) -> AnyObject?
            let original = unsafeBitCast(implementation, to: Original.self)
            let block: @convention(block) (AnyObject, AnyObject?, AnyObject?, AnyObject?, AnyObject?) -> AnyObject? = { bundle, a, b, c, d in
                override(bundle, [a, b, c, d], tableIndex: tableIndex, selector: name, appPath: appPath) ?? original(bundle, selector, a, b, c, d)
            }
            replacement = block
        case "@@:@@@@@":
            typealias Original = @convention(c) (AnyObject, Selector, AnyObject?, AnyObject?, AnyObject?, AnyObject?, AnyObject?) -> AnyObject?
            let original = unsafeBitCast(implementation, to: Original.self)
            let block: @convention(block) (AnyObject, AnyObject?, AnyObject?, AnyObject?, AnyObject?, AnyObject?) -> AnyObject? = { bundle, a, b, c, d, e in
                override(bundle, [a, b, c, d, e], tableIndex: tableIndex, selector: name, appPath: appPath) ?? original(bundle, selector, a, b, c, d, e)
            }
            replacement = block
        case "@@:@@@@@B":
            typealias Original = @convention(c) (AnyObject, Selector, AnyObject?, AnyObject?, AnyObject?, AnyObject?, AnyObject?, Bool) -> AnyObject?
            let original = unsafeBitCast(implementation, to: Original.self)
            let block: @convention(block) (AnyObject, AnyObject?, AnyObject?, AnyObject?, AnyObject?, AnyObject?, Bool) -> AnyObject? = { bundle, a, b, c, d, e, flag in
                override(bundle, [a, b, c, d, e], tableIndex: tableIndex, selector: name, appPath: appPath) ?? original(bundle, selector, a, b, c, d, e, flag)
            }
            replacement = block
        default:
            return false
        }
        method_setImplementation(method, imp_implementationWithBlock(replacement))
        return true
    }
}
