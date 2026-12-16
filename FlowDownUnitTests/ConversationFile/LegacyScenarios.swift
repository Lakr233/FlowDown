import Foundation
@testable import Storage

/// Legacy conversations shaped like the rows the app writes, shared by the converter and the request parity suites.
enum LegacyScenarios {
    static let placeholder = "Thinking finished without output any content."
    static let promptTimestamp = "2026-12-09 22:52 Wednesday (Asia/Shanghai, GMT+08:00)"
    static let olderVersionId = "9A1B2C3D-0000-4000-8000-00000000000A"
    static let oldestVersionId = "9A1B2C3D-0000-4000-8000-00000000000B"

    static func milliseconds(_ date: Date) -> Double { date.timeIntervalSince1970 * 1000 }

    static func version(_ id: String, _ document: String, reasoning: String = "", thinking: Double = 0, at date: Date) -> [String: Any] {
        ["id": id, "document": document, "reasoningContent": reasoning, "thinkingDuration": thinking, "createdAt": milliseconds(date)]
    }

    static var webSearchStatus: Message.WebSearchStatus {
        var status = Message.WebSearchStatus()
        status.id = UUID(uuidString: "11111111-2222-4333-8444-555555555555")!
        status.queries = ["flowdown news", "flowdown 6"]
        status.currentQuery = 1
        status.numberOfSource = 2
        status.numberOfWebsites = 2
        status.numberOfResults = 2
        status.proccessProgress = 1
        status.searchResults = [
            .init(title: #"FlowDown "6" / news"#, url: URL(string: "https://flowdown.ai/news?a=1&b=2")!),
            .init(title: "Second result", url: URL(string: "https://example.org/")!),
        ]
        return status
    }

    /// Every role, every metadata key, the three attachment types, groups with and without their assistant row, legacy
    /// tool rows, a web search, a running tool, error rows, a reasoning-only reply, removed rows and previous versions.
    static func rich() -> (factory: LegacyFactory, ids: [String: String]) {
        var f = LegacyFactory()
        var ids: [String: String] = [:]
        f.conversation.icon = LegacyFactory.png
        f.conversation.isFavorite = true
        f.conversation.shouldAutoRename = false

        ids["system"] = f.add("system", "You are FlowDown.")
        ids["question"] = f.add("user", "Describe these files.", metadata: ["prompt_timestamp": promptTimestamp])
        ids["image"] = f.attach(to: ids["question"]!, type: "image", name: "photo.jpg", image: LegacyFactory.jpeg, preview: LegacyFactory.previewJPEG, text: "A red square")
        ids["audio"] = f.attach(to: ids["question"]!, type: "audio", name: "memo.m4a", image: LegacyFactory.m4a, text: "Transcript: hello")
        ids["document"] = f.attach(to: ids["question"]!, type: "text", name: "notes.txt", text: "Line one\nLine two / three", suffix: "notes-suffix")
        let oldest = f.nextDate()
        let older = f.nextDate()
        let current = f.nextDate()
        ids["reply"] = f.add("assistant", "Here is what I see.", reasoning: "Looking at the files.", thinking: 1.5, fold: true, metadata: [
            "model_id": "cloud-model",
            "version_created_at": milliseconds(current),
            "previous_versions": [
                version(olderVersionId, "An older answer.", reasoning: "Older thoughts.", thinking: 0.25, at: older),
                version(oldestVersionId, "The oldest answer.", at: oldest),
            ],
        ])

        ids["toolTurn"] = f.add("user", "Search the web and fetch the page.", metadata: ["prompt_timestamp": promptTimestamp])
        ids["owner"] = f.add("assistant", placeholder, reasoning: "I will use tools.", thinking: 0.123456, metadata: [
            "model_id": "responses-model", "tool_call_group": "GROUP-1", "placeholder_document": placeholder,
        ])
        ids["fetch"] = f.add("toolHint", metadata: [
            "tool_request": FDConv.toolRequest(id: "call_fetch", name: "fetch_page", args: #"{"url":"https://example.com/a?b=1"}"#),
            "tool_call_group": "GROUP-1", "tool_call_index": 1,
            "tool_extra_fields": ["thought_signature": "c2ln", "nested": ["a": 1]],
            "model_output": "Page text from example.com",
        ], toolStatus: .init(name: "fetch_page", state: 1, message: "Fetched example.com"))
        ids["search"] = f.add("toolHint", metadata: [
            "tool_request": FDConv.toolRequest(id: "call_search", name: "search", args: "not json at all"),
            "tool_call_group": "GROUP-1", "tool_call_index": 0,
        ], toolStatus: .init(name: "search", state: 2, message: "Search failed: offline"))
        ids["holder"] = f.add("user", "", metadata: ["attachment_holder": true, "tool_call_group": "GROUP-1"])
        ids["holderImage"] = f.attach(to: ids["holder"]!, type: "image", name: "screenshot.png", image: LegacyFactory.png, preview: LegacyFactory.png)
        ids["answer"] = f.add("assistant", "Both tools ran.", metadata: ["model_id": "mlx-local"])
        ids["hint"] = f.add("hint", "Model switched to Qwen3-4B.")
        ids["legacyHint"] = f.add("userAttachmentHint", "Attached 1 file.")

        ids["webTurn"] = f.add("user", "What is new?")
        ids["web"] = f.add("webSearch", metadata: [
            "tool_request": FDConv.toolRequest(id: "call_web", name: "web_search", args: #"{"query":"flowdown news"}"#),
        ], webSearch: webSearchStatus)
        ids["webAnswer"] = f.add("assistant", "Here is the news.", metadata: ["model_id": "cloud-model"])

        ids["oldTurn"] = f.add("user", "Calculate and wait.")
        ids["oldPlaceholder"] = f.add("assistant", placeholder, reasoning: "Calling the calculator.", metadata: ["placeholder_document": placeholder])
        ids["oldTool"] = f.add("toolHint", metadata: [
            "tool_request": FDConv.toolRequest(id: "call_calc", name: "calculator", args: #"{"x":1}"#),
        ], toolStatus: .init(name: "calculator", state: 1, message: ""))
        ids["running"] = f.add("toolHint", metadata: [
            "tool_request": FDConv.toolRequest(id: "call_slow", name: "slow_tool", args: "{}"),
        ], toolStatus: .init(name: "slow_tool", state: 0, message: "Running"))
        ids["error"] = f.add("assistant", "```error\nThe server returned 503.", metadata: ["model_id": "cloud-model"])
        ids["legacyError"] = f.add("assistant", "```\nLegacy failure text.")
        ids["reasoningOnly"] = f.add("assistant", "", reasoning: "Only thinking, no text.", thinking: 2)

        ids["orphanTurn"] = f.add("user", "Use a tool again.")
        ids["orphanOwner"] = f.add("assistant", "Calling a tool.", metadata: ["tool_call_group": "GROUP-2", "model_id": "cloud-model"])
        ids["orphanCall"] = f.add("toolHint", metadata: [
            "tool_request": FDConv.toolRequest(id: "call_orphan", name: "lookup", args: #"{"q":"x"}"#),
            "tool_call_group": "GROUP-2", "tool_call_index": 0, "model_output": "orphan output",
        ], toolStatus: .init(name: "lookup", state: 1, message: "Looked up"))
        ids["orphanAnswer"] = f.add("assistant", "Done with the tool.", metadata: ["model_id": "cloud-model"])

        ids["removedTurn"] = f.add("user", "A question that was deleted.")
        ids["removedAttachment"] = f.attach(to: ids["removedTurn"]!, type: "image", name: "gone.jpg", image: LegacyFactory.jpeg)
        ids["removedReply"] = f.add("assistant", "A reply that was deleted.")
        ids["final"] = f.add("user", "Thanks!")
        let deletion = f.nextDate()
        f.remove(ids["orphanOwner"]!, at: deletion)
        f.remove(ids["removedTurn"]!, at: deletion)
        f.remove(ids["removedReply"]!, at: deletion)
        return (f, ids)
    }

    /// A turn whose reply called two tools in one response, then answered.
    static func toolGroup() -> (factory: LegacyFactory, ids: [String: String]) {
        var f = LegacyFactory(title: "Tool Group")
        var ids: [String: String] = [:]
        ids["turn"] = f.add("user", "Look up two things.")
        ids["owner"] = f.add("assistant", "Looking them up.", metadata: ["tool_call_group": "GROUP-T", "model_id": "cloud-model"])
        ids["first"] = f.add("toolHint", metadata: [
            "tool_request": FDConv.toolRequest(id: "call_1", name: "lookup", args: #"{"q":"one"}"#),
            "tool_call_group": "GROUP-T", "tool_call_index": 0, "model_output": "first output",
        ], toolStatus: .init(name: "lookup", state: 1, message: "Looked up one"))
        ids["second"] = f.add("toolHint", metadata: [
            "tool_request": FDConv.toolRequest(id: "call_2", name: "lookup", args: #"{"q":"two"}"#),
            "tool_call_group": "GROUP-T", "tool_call_index": 1, "model_output": "second output",
        ], toolStatus: .init(name: "lookup", state: 1, message: "Looked up two"))
        ids["answer"] = f.add("assistant", "Here are both.", metadata: ["model_id": "cloud-model"])
        ids["next"] = f.add("user", "Thanks.")
        return (f, ids)
    }

    /// Two turns whose replies each called one tool with the same id (`call_0`), as providers that number calls per
    /// response do.
    static func duplicateCallIds() -> (factory: LegacyFactory, ids: [String: String]) {
        var f = LegacyFactory(title: "Duplicate Call Ids")
        var ids: [String: String] = [:]
        for turn in 1 ... 2 {
            let group = "GROUP-D\(turn)"
            ids["turn\(turn)"] = f.add("user", "Look up thing \(turn).")
            ids["owner\(turn)"] = f.add("assistant", "Looking up thing \(turn).", metadata: ["tool_call_group": group, "model_id": "cloud-model"])
            ids["call\(turn)"] = f.add("toolHint", metadata: [
                "tool_request": FDConv.toolRequest(id: "call_0", name: "lookup", args: #"{"q":"\#(turn)"}"#),
                "tool_call_group": group, "tool_call_index": 0, "model_output": "output \(turn)",
            ], toolStatus: .init(name: "lookup", state: 1, message: "Looked up \(turn)"))
            ids["answer\(turn)"] = f.add("assistant", "Here is thing \(turn).", metadata: ["model_id": "cloud-model"])
        }
        return (f, ids)
    }

    /// Rows that have a result but no call (Ato 5198): a web search recorded before searching was a tool call (no
    /// metadata), older tool rows without `tool_request` (finished, still running, and one inside a group next to a real
    /// call), and removed ones (metadata kept, and cleared).
    static func legacySteps(removing: Bool = true) -> (factory: LegacyFactory, ids: [String: String]) {
        var f = LegacyFactory(title: "Legacy Steps")
        var ids: [String: String] = [:]
        ids["turn"] = f.add("user", "What changed today?")
        ids["preSearch"] = f.add("webSearch", webSearch: webSearchStatus)
        ids["answer"] = f.add("assistant", "Here is what changed.", metadata: ["model_id": "cloud-model"])
        ids["toolTurn"] = f.add("user", "Run the old tools.")
        ids["oldStep"] = f.add("toolHint", metadata: ["model_output": "old tool output"], toolStatus: .init(name: "old_tool", state: 1, message: "Old tool finished"))
        ids["runningStep"] = f.add("toolHint", toolStatus: .init(name: "slow_old_tool", state: 0, message: "Running"))
        ids["owner"] = f.add("assistant", "Using a tool.", metadata: ["tool_call_group": "GROUP-L", "model_id": "cloud-model"])
        ids["groupCall"] = f.add("toolHint", metadata: [
            "tool_request": FDConv.toolRequest(id: "call_l", name: "lookup", args: #"{"q":"l"}"#),
            "tool_call_group": "GROUP-L", "tool_call_index": 0, "model_output": "lookup output",
        ], toolStatus: .init(name: "lookup", state: 1, message: "Looked up"))
        ids["groupStep"] = f.add("toolHint", metadata: ["tool_call_group": "GROUP-L", "tool_call_index": 1], toolStatus: .init(name: "broken_tool", state: 2, message: "The call could not be read"))
        ids["reply"] = f.add("assistant", "Done.", metadata: ["model_id": "cloud-model"])
        ids["searchTurn"] = f.add("user", "Search again.")
        ids["removedStep"] = f.add("toolHint", metadata: ["model_output": "removed output"], toolStatus: .init(name: "old_tool", state: 1, message: "Removed step"))
        ids["removedSearch"] = f.add("webSearch", webSearch: webSearchStatus)
        ids["final"] = f.add("assistant", "Nothing new.", metadata: ["model_id": "cloud-model"])
        if removing {
            let deletion = f.nextDate()
            f.remove(ids["removedStep"]!, at: deletion, clearMetadata: false)
            f.remove(ids["removedSearch"]!, at: deletion)
        }
        return (f, ids)
    }

    /// A question, a reply with previous versions, and a follow-up.
    static func versions() -> (factory: LegacyFactory, ids: [String: String]) {
        var f = LegacyFactory(title: "Versions")
        var ids: [String: String] = [:]
        ids["turn"] = f.add("user", "Write a haiku.")
        let first = f.nextDate()
        let second = f.nextDate()
        ids["reply"] = f.add("assistant", "Third haiku.", metadata: [
            "previous_versions": [
                version(olderVersionId, "Second haiku.", at: second),
                version(oldestVersionId, "First haiku.", reasoning: "Counting syllables.", thinking: 0.5, at: first),
            ],
        ])
        ids["next"] = f.add("user", "Nice.")
        ids["nextReply"] = f.add("assistant", "Thank you.")
        return (f, ids)
    }

    /// A question with an image and a document, its reply, and a follow-up.
    static func attachments() -> (factory: LegacyFactory, ids: [String: String]) {
        var f = LegacyFactory(title: "Attachments")
        var ids: [String: String] = [:]
        ids["turn"] = f.add("user", "Read these.")
        ids["image"] = f.attach(to: ids["turn"]!, type: "image", name: "a.png", image: LegacyFactory.png, preview: LegacyFactory.previewJPEG, text: "An image")
        ids["document"] = f.attach(to: ids["turn"]!, type: "text", name: "b.txt", text: "Document body")
        ids["reply"] = f.add("assistant", "Read them.")
        ids["next"] = f.add("user", "And now?")
        return (f, ids)
    }

    /// Ato 5332: a user message with an image and an audio clip of the same creation time, the image inserted first
    /// (lower rowid) and its id sorting after the audio's. Today `attachment(for:)` gives the image first. The marks
    /// `tied-image` / `tied-audio` are in whatever today's request sends for each (description or name).
    static func tiedAttachments(
        imageId: String = "FFFFFFFF-0000-4000-8000-000000000001", audioId: String = "00000000-0000-4000-8000-000000000002",
    ) -> (factory: LegacyFactory, ids: [String: String]) {
        var f = LegacyFactory(title: "Tied Attachments")
        var ids: [String: String] = [:]
        ids["question"] = f.add("user", "What is in the picture and the clip?")
        let tied = f.nextDate()
        ids["image"] = f.attach(to: ids["question"]!, type: "image", name: "tied-image.png", image: LegacyFactory.png, text: "tied-image", id: imageId, at: tied)
        ids["audio"] = f.attach(to: ids["question"]!, type: "audio", name: "tied-audio.m4a", image: LegacyFactory.m4a, text: "tied-audio", id: audioId, at: tied)
        ids["reply"] = f.add("assistant", "A cat, and a bird singing.")
        return (f, ids)
    }

    /// A long conversation shaped like heavy use, for timings: every turn is a question with the prompt time and a
    /// reply with reasoning; every 4th reply first calls two tools in one group, every 9th has two previous versions,
    /// every 15th question carries an image and a document, and every 25th reply was deleted.
    static func long(turns: Int, conversationId: String, base: Date) -> LegacyFactory {
        var f = LegacyFactory(conversationId: conversationId, base: base, title: "Long \(turns)")
        let paragraph = String(repeating: "FlowDown keeps the whole conversation on the device and sends it again each turn. ", count: 6)
        var deleted: [String] = []
        for turn in 0 ..< turns {
            let question = f.add("user", "Question \(turn). " + String(paragraph.prefix(160)), metadata: ["prompt_timestamp": promptTimestamp])
            if turn % 15 == 7 {
                f.attach(to: question, type: "image", name: "image-\(turn).png", image: LegacyFactory.png + Data("\(conversationId)-\(turn)".utf8), preview: LegacyFactory.previewJPEG)
                f.attach(to: question, type: "text", name: "notes-\(turn).txt", text: "Notes \(turn)\n" + paragraph)
            }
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
            if turn % 9 == 4 {
                let first = f.nextDate()
                let second = f.nextDate()
                metadata["previous_versions"] = [
                    version(LegacyFactory.id(turn * 2 + 1, prefix: "9A1B2C3D"), "Second try. " + paragraph, at: second),
                    version(LegacyFactory.id(turn * 2 + 2, prefix: "9A1B2C3D"), "First try.", reasoning: "Thinking.", thinking: 0.5, at: first),
                ]
                metadata["version_created_at"] = milliseconds(f.nextDate())
            }
            let reply = f.add("assistant", "Answer \(turn). " + paragraph + paragraph, reasoning: "Reasoning \(turn). " + paragraph, thinking: 2.5, metadata: metadata)
            if turn % 25 == 24 { deleted.append(reply) }
        }
        let deletion = f.nextDate()
        for id in deleted { f.remove(id, at: deletion) }
        return f
    }
}
