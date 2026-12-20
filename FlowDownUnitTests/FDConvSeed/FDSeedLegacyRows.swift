@preconcurrency @testable import FlowDown
import Foundation
@testable import Storage
import class Storage.Attachment
import UIKit

/// Builds rows the way they sit in the database, with the dates and flags given, for shapes the current pipeline no longer writes.
/// Nothing here goes through `insertSyncable`, which would stamp every row with the current time.
struct FDSeedRowFactory {
    var deviceId: String = Storage.deviceId

    static func json(_ object: Any) -> Data? {
        try? JSONSerialization.data(withJSONObject: object, options: [.fragmentsAllowed])
    }

    static func icon(_ emoji: String, size: CGFloat = 128) -> Data { emoji.textToImage(size: size)?.pngData() ?? Data() }

    func conversation(
        title: String, creation: Date, icon: Data = Data(), modelId: String? = nil,
        favorite: Bool = false, autoRename: Bool = false, removedAt: Date? = nil,
    ) -> Conversation {
        let conversation = Conversation(deviceId: deviceId)
        conversation.update(\.title, to: title)
        conversation.update(\.icon, to: icon)
        conversation.update(\.isFavorite, to: favorite)
        conversation.update(\.shouldAutoRename, to: autoRename)
        if let modelId { conversation.update(\.modelId, to: modelId) }
        conversation.update(\.creation, to: creation)
        if removedAt != nil { conversation.update(\.removed, to: true) }
        conversation.markModified(removedAt ?? creation)
        return conversation
    }

    func message(
        _ conversation: String, _ role: Message.Role, at date: Date, document: String = "", reasoning: String = "",
        thinking: Double = 0, metadata: [String: Any]? = nil, tool: Message.ToolStatus? = nil,
        search: Message.WebSearchStatus? = nil, removedAt: Date? = nil,
    ) -> Message {
        let message = Message(deviceId: deviceId)
        message.update(\.conversationId, to: conversation)
        message.update(\.role, to: role)
        message.update(\.document, to: document)
        message.update(\.reasoningContent, to: reasoning)
        message.update(\.thinkingDuration, to: thinking)
        if let metadata, !metadata.isEmpty { message.update(\.metadata, to: Self.json(metadata)) }
        if let tool { message.assign(\.toolStatus, to: tool) }
        if let search { message.assign(\.webSearchStatus, to: search) }
        message.update(\.creation, to: date)
        if removedAt != nil { message.update(\.removed, to: true) }
        message.markModified(removedAt ?? date)
        return message
    }

    func attachment(
        _ message: String, type: String, name: String, at date: Date, image: Data = Data(), preview: Data = Data(),
        text: String = "", suffix: String = UUID().uuidString, removedAt: Date? = nil,
    ) -> Attachment {
        let attachment = Attachment(deviceId: deviceId)
        attachment.update(\.messageId, to: message)
        attachment.update(\.type, to: type)
        attachment.update(\.name, to: name)
        attachment.update(\.imageRepresentation, to: image)
        attachment.update(\.previewImageData, to: preview)
        attachment.update(\.representedDocument, to: text)
        attachment.update(\.storageSuffix, to: suffix)
        attachment.update(\.creation, to: date)
        if removedAt != nil { attachment.update(\.removed, to: true) }
        attachment.markModified(removedAt ?? date)
        return attachment
    }

    /// Inserts new rows as they are: dates, `removed` and `modified` stay what the rows say, and nothing is queued for upload.
    static func insert(into storage: Storage, conversations: [Conversation] = [], messages: [Message] = [], attachments: [Attachment] = []) throws {
        try storage.putSyncable(conversations, restoreInsertModified: false, skipSync: true)
        try storage.putSyncable(messages, restoreInsertModified: false, skipSync: true)
        try storage.putSyncable(attachments, restoreInsertModified: false, skipSync: true)
    }

    static func toolRequest(id: String, name: String, args: [String: Any]) -> [String: Any] {
        let encoded = (try? JSONSerialization.data(withJSONObject: args, options: [.sortedKeys])).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        return ["id": id, "name": name, "args": encoded]
    }

    static func callID() -> String { "call_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(24).lowercased() }
}

/// One conversation written with Storage instead of the pipeline, and why.
struct FDSeedStorageConversation {
    let id: String
    let scenario: String
    let sourceCommits: [String]
    let notes: [String]
}

/// Legacy and Ato-extra rows for the seed database. Each conversation names the commit whose code wrote that shape.
struct FDSeedLegacyWriter {
    let storage: Storage
    let modelID: String
    let factory = FDSeedRowFactory()

    static func date(_ text: String) -> Date { ISO8601DateFormatter().date(from: text) ?? FDSeedClock.now }

    // MARK: Web search before it became a tool (53568d2f^)

    func webSearchPreAction() throws -> FDSeedStorageConversation {
        var t = Self.date("2026-07-21T09:12:00Z")
        func tick(_ seconds: TimeInterval = 7) -> Date {
            t = t.addingTimeInterval(seconds)
            return t
        }
        let conv = factory.conversation(title: "Seed legacy-websearch-preaction", creation: t, icon: FDSeedRowFactory.icon("\u{1F50E}"), modelId: modelID)
        var messages: [Message] = []
        messages.append(factory.message(conv.id, .system, at: tick(1), document: "You are a helpful assistant. Answer in the language of the question."))
        messages.append(factory.message(conv.id, .user, at: tick(), document: "[seed:legacy-websearch-preaction] What changed in Swift 6.2 concurrency?"))
        var found = Message.WebSearchStatus()
        found.queries = ["Swift 6.2 concurrency changes", "Swift 6.2 approachable concurrency", "swift.org blog Swift 6.2 released"]
        found.currentQuery = 2
        found.currentQueryBeginDate = t.addingTimeInterval(3)
        found.currentSource = 3
        found.numberOfSource = 3
        found.numberOfWebsites = 6
        found.numberOfResults = 5
        found.proccessProgress = 0
        found.searchResults = [
            .init(title: "Swift 6.2 Released", url: URL(string: "https://www.swift.org/blog/swift-6.2-released/")!),
            .init(title: "Approachable Concurrency (SE-0466)", url: URL(string: "https://github.com/swiftlang/swift-evolution/blob/main/proposals/0466-control-default-actor-isolation.md")!),
            .init(title: "nonisolated(nonsending) by default (SE-0461)", url: URL(string: "https://github.com/swiftlang/swift-evolution/blob/main/proposals/0461-async-function-isolation.md")!),
            .init(title: "What\u{2019}s new in Swift - WWDC25", url: URL(string: "https://developer.apple.com/videos/play/wwdc2025/245/")!),
            .init(title: "Swift Forums: 6.2 migration notes", url: URL(string: "https://forums.swift.org/c/development/announcements/")!),
        ]
        messages.append(factory.message(conv.id, .webSearch, at: tick(), search: found))
        messages.append(factory.message(
            conv.id, .assistant, at: tick(18),
            document: "Swift 6.2 makes single-threaded code easier to write: a module can default to main-actor isolation [1](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0466-control-default-actor-isolation.md), and `nonisolated` async functions now run on the caller\u{2019}s actor [2](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0461-async-function-isolation.md). The release post has the full list [3](https://www.swift.org/blog/swift-6.2-released/).",
            reasoning: "The search results cover SE-0466 and SE-0461; summarise both and cite the release post.", thinking: 4,
        ))
        messages.append(factory.message(conv.id, .user, at: tick(60), document: "[seed:legacy-websearch-preaction] Any news about the FlowDown 6 release date?"))
        var empty = Message.WebSearchStatus()
        empty.queries = ["FlowDown 6 release date"]
        empty.currentQueryBeginDate = t.addingTimeInterval(2)
        empty.numberOfSource = 1
        empty.proccessProgress = -1
        messages.append(factory.message(conv.id, .webSearch, at: tick(), search: empty))
        messages.append(factory.message(conv.id, .assistant, at: tick(9), document: "```\nNo web search results."))
        messages.append(factory.message(conv.id, .user, at: tick(40), document: "[seed:legacy-websearch-preaction] Thanks. What is 2 + 2?"))
        messages.append(factory.message(conv.id, .assistant, at: tick(4), document: "I have determined that no web search is needed for this query."))
        messages.append(factory.message(conv.id, .assistant, at: tick(3), document: "2 + 2 = 4."))
        try FDSeedRowFactory.insert(into: storage, conversations: [conv], messages: messages)
        return .init(
            id: conv.id, scenario: "legacy-websearch-preaction",
            sourceCommits: [
                "53568d2f^ (Merge Web Search Into Tool Call, 2026-08-08): Pipeline/PreAction/ConversationSession+WebSearch.swift preprocessSearchQueries wrote a webSearch row after the user row, up to 3 queries, no tool_request; no results set proccessProgress -1",
                "53568d2f^ Execute.swift: errors were assistant rows \"```\\n\" + description (\"No web search results.\")",
            ],
            notes: ["Search results were only added to the in-memory request (web_document blocks), never stored as attachments."],
        )
    }

    // MARK: Web search as a tool (664835bf^)

    func webSearchToolPath() throws -> FDSeedStorageConversation {
        var t = Self.date("2026-10-02T14:30:00Z")
        func tick(_ seconds: TimeInterval = 6) -> Date {
            t = t.addingTimeInterval(seconds)
            return t
        }
        let conv = factory.conversation(title: "Seed legacy-websearch-tool", creation: t, icon: FDSeedRowFactory.icon("\u{1F310}"), modelId: modelID)
        var messages: [Message] = []
        messages.append(factory.message(conv.id, .system, at: tick(1), document: "You are a helpful assistant."))
        messages.append(factory.message(conv.id, .user, at: tick(), document: "[seed:legacy-websearch-tool] Find the latest SQLite release notes."))
        messages.append(factory.message(conv.id, .assistant, at: tick(3), document: "Searching the web for the latest SQLite release.", metadata: ["model_id": modelID]))
        var status = Message.WebSearchStatus()
        status.queries = ["SQLite latest release notes"]
        status.currentQueryBeginDate = t.addingTimeInterval(1)
        status.currentSource = 1
        status.numberOfSource = 1
        status.numberOfWebsites = 4
        status.numberOfResults = 4
        status.proccessProgress = 1.0
        status.searchResults = [
            .init(title: "SQLite Release History", url: URL(string: "https://www.sqlite.org/changes.html")!),
            .init(title: "SQLite News", url: URL(string: "https://www.sqlite.org/news.html")!),
            .init(title: "SQLite Download Page", url: URL(string: "https://www.sqlite.org/download.html")!),
            .init(title: "SQLite Forum", url: URL(string: "https://sqlite.org/forum/forum")!),
        ]
        let request = FDSeedRowFactory.toolRequest(id: FDSeedRowFactory.callID(), name: "web_search", args: ["query": "SQLite latest release notes"])
        messages.append(factory.message(conv.id, .webSearch, at: tick(), metadata: ["tool_request": request], search: status))
        messages.append(factory.message(
            conv.id, .assistant, at: tick(14),
            document: "The release history lists every change by version [^1], and the news page summarises the latest release [^2].\n\n- Download: [^3]",
            metadata: ["model_id": modelID],
        ))
        messages.append(factory.message(conv.id, .user, at: tick(50), document: "[seed:legacy-websearch-tool] And the release date of SQLite 9?"))
        messages.append(factory.message(conv.id, .assistant, at: tick(3), document: "", metadata: ["model_id": modelID]))
        var failed = Message.WebSearchStatus()
        failed.queries = ["SQLite 9 release date"]
        failed.currentQueryBeginDate = t.addingTimeInterval(1)
        failed.numberOfSource = 1
        failed.proccessProgress = -1
        let failedRequest = FDSeedRowFactory.toolRequest(id: FDSeedRowFactory.callID(), name: "web_search", args: ["query": "SQLite 9 release date"])
        messages.append(factory.message(conv.id, .webSearch, at: tick(), metadata: ["tool_request": failedRequest], search: failed))
        messages.append(factory.message(conv.id, .assistant, at: tick(8), document: "I couldn\u{2019}t find anything about SQLite 9; it has not been announced.", metadata: ["model_id": modelID]))
        try FDSeedRowFactory.insert(into: storage, conversations: [conv], messages: messages)
        return .init(
            id: conv.id, scenario: "legacy-websearch-tool",
            sourceCommits: [
                "664835bf^ (Remove Per-Conversation Model Selection And Built-In Web Search (#394), 2026-11-24): ModelTools/Supplement/MTWebSearchTool.swift and ConversationSession+ToolCalls.swift wrote a webSearch row with tool_request {id, name: web_search, args}, queries = [query], search results appended, proccessProgress 1.0 when done and -1 on failure; the assistant row before it carries model_id",
            ],
            notes: ["The second turn keeps the empty assistant row the model left before its tool call."],
        )
    }

    // MARK: Tool rows before #497 (5e084a3d)

    func toolRowsBefore497(scraperName: String, scriptName: String) throws -> FDSeedStorageConversation {
        var t = Self.date("2026-12-14T08:05:00Z")
        func tick(_ seconds: TimeInterval = 5) -> Date {
            t = t.addingTimeInterval(seconds)
            return t
        }
        let conv = factory.conversation(title: "Seed legacy-tool-rows", creation: t, icon: FDSeedRowFactory.icon("\u{1F9F0}"), modelId: modelID)
        var messages: [Message] = []
        var attachments: [Attachment] = []
        messages.append(factory.message(conv.id, .system, at: tick(1), document: "You are a helpful assistant."))
        messages.append(factory.message(
            conv.id, .user, at: tick(), document: "[seed:legacy-tool-rows] Read example.com, then show me logo.png from my folder.",
            metadata: ["prompt_timestamp": "2026-12-14 16:05 Monday (Asia/Shanghai, GMT+08:00)"],
        ))
        messages.append(factory.message(conv.id, .assistant, at: tick(2), document: "I\u{2019}ll read the page and open the logo.", metadata: ["model_id": modelID]))
        let scrape = FDSeedRowFactory.toolRequest(id: FDSeedRowFactory.callID(), name: "scrape_web_page", args: ["url": "https://example.com"])
        messages.append(factory.message(
            conv.id, .toolHint, at: tick(), metadata: ["tool_request": scrape],
            tool: .init(name: scraperName, state: 1, message: "Example Domain\nThis domain is for use in illustrative examples in documents."),
        ))
        let script = FDSeedRowFactory.toolRequest(id: FDSeedRowFactory.callID(), name: "flowdown_script", args: ["script": "return FlowDown.readImage(\"logo.png\")"])
        let summary = "Collected 1 attachments from tool \(scriptName)."
        messages.append(factory.message(
            conv.id, .toolHint, at: tick(), metadata: ["tool_request": script],
            tool: .init(name: scriptName, state: 1, message: "{\"path\":\"logo.png\",\"width\":96,\"height\":96}\n\(summary)"),
        ))
        let holder = factory.message(conv.id, .user, at: tick(1), document: summary, metadata: ["attachment_holder": true])
        messages.append(holder)
        let raw = FDSeedMedia.alphaPNG(seed: 41, side: 96, label: "logo")
        attachments.append(factory.attachment(holder.id, type: "image", name: "Tool Provided Image", at: holder.creation, image: raw, preview: raw))
        let bad = FDSeedRowFactory.toolRequest(id: FDSeedRowFactory.callID(), name: "scrape_web_page", args: ["url": "notaurl"])
        messages.append(factory.message(conv.id, .toolHint, at: tick(), metadata: ["tool_request": bad], tool: .init(name: scraperName, state: 2, message: "Invalid URL provided")))
        messages.append(factory.message(
            conv.id, .assistant, at: tick(9),
            document: "example.com is a placeholder page for documentation. The logo is the teal circle shown above.",
            metadata: ["model_id": modelID],
        ))
        try FDSeedRowFactory.insert(into: storage, conversations: [conv], messages: messages, attachments: attachments)
        return .init(
            id: conv.id, scenario: "legacy-tool-rows",
            sourceCommits: [
                "5e084a3d (#496, 2026-12-14), the parent of 190eb6dd (#497): toolHint rows carry ToolStatus and metadata {tool_request} only (no tool_call_group, tool_call_index, model_output or tool_extra_fields); tool image holder rows carry only attachment_holder; tool images were stored as returned",
            ],
            notes: [],
        )
    }

    // MARK: Deprecated attachment hint rows and old error rows

    func attachmentHintAndLegacyErrors() throws -> FDSeedStorageConversation {
        var t = Self.date("2025-05-10T07:40:00Z")
        func tick(_ seconds: TimeInterval = 8) -> Date {
            t = t.addingTimeInterval(seconds)
            return t
        }
        let conv = factory.conversation(title: "Seed legacy-attachment-hint", creation: t, modelId: modelID)
        var messages: [Message] = []
        var attachments: [Attachment] = []
        messages.append(factory.message(conv.id, .system, at: tick(1), document: "You are a helpful assistant."))
        let user = factory.message(conv.id, .user, at: tick(), document: "[seed:legacy-attachment-hint] Summarise the attached notes.")
        messages.append(user)
        let notes = "Standup notes\n- Ship the storage migration\n- Review sync conflicts\n- \u{4E0B}\u{5468}\u{4E00}\u{53D1}\u{5E03}"
        attachments.append(factory.attachment(user.id, type: "text", name: "standup-notes.txt", at: user.creation, text: notes, suffix: "standup-notes.txt"))
        messages.append(factory.message(conv.id, .userAttachmentHint, at: tick(1), document: "standup-notes.txt"))
        messages.append(factory.message(conv.id, .assistant, at: tick(6), document: "```\nThe request timed out."))
        messages.append(factory.message(conv.id, .user, at: tick(30), document: "[seed:legacy-attachment-hint] Try again please."))
        messages.append(factory.message(conv.id, .userAttachmentHint, at: tick(1), document: "standup-notes.txt"))
        messages.append(factory.message(
            conv.id, .assistant, at: tick(7),
            document: "The notes list three items: ship the storage migration, review sync conflicts, and a release next Monday (\u{4E0B}\u{5468}\u{4E00}\u{53D1}\u{5E03}).",
        ))
        try FDSeedRowFactory.insert(into: storage, conversations: [conv], messages: messages, attachments: attachments)
        return .init(
            id: conv.id, scenario: "legacy-attachment-hint",
            sourceCommits: [
                "4a382946 (Initial Commit @ FlowDown, 2025-04-27): Message.Role.userAttachmentHint exists, documented as deprecated (attachments live in their own table) and counted as a supplement row; no writer exists anywhere in the history",
                "d5ec7f32^ (Show Errors As Red Collapsible Row (#397), 2026-11-24): assistant error rows were \"```\\n\" + description",
            ],
            notes: ["userAttachmentHint is modelled as a supplement row after the user row whose document names the attachment, since no code ever wrote one."],
        )
    }

    // MARK: Ato extras: fractional thinking durations

    func fractionalThinking(now: Date) throws -> FDSeedStorageConversation {
        var t = now.addingTimeInterval(-6 * 86400)
        func tick(_ seconds: TimeInterval = 9) -> Date {
            t = t.addingTimeInterval(seconds)
            return t
        }
        let conv = factory.conversation(title: "Seed ato-fractional-thinking", creation: t, icon: FDSeedRowFactory.icon("\u{23F1}\u{FE0F}"), modelId: modelID)
        var messages: [Message] = []
        messages.append(factory.message(conv.id, .system, at: tick(1), document: "You are a helpful assistant."))
        let questions: [(number: Int, answer: String, reasoning: String)] = [
            (97, "Yes, 97 is prime: no number from 2 to 9 divides it. \u{2705}", "Check divisors up to the square root: 2, 3, 5, 7. None divides 97."),
            (99, "No, 99 = 9 \u{00D7} 11.", "Digit sum 18 is divisible by 9, so 99 is not prime."),
            (101, "Yes, 101 is prime. \u{2705}", "Check divisors up to 10: 2, 3, 5, 7. None divides 101."),
        ]
        for (index, duration) in [3.27, 0.5, 12.75].enumerated() {
            let question = questions[index]
            messages.append(factory.message(conv.id, .user, at: tick(), document: "[seed:ato-fractional-thinking] Question \(index + 1): is \(question.number) prime?"))
            messages.append(factory.message(
                conv.id, .assistant, at: tick(duration + 2), document: question.answer,
                reasoning: question.reasoning, thinking: duration, metadata: ["model_id": modelID],
            ))
        }
        try FDSeedRowFactory.insert(into: storage, conversations: [conv], messages: messages)
        return .init(
            id: conv.id, scenario: "ato-fractional-thinking", sourceCommits: [],
            notes: ["The pipeline counts thinkingDuration with a 1 s timer, so it only writes whole seconds; 3.27, 0.5 and 12.75 are written directly."],
        )
    }

    // MARK: Ato extras: removed rows inside the 30-day window

    /// Rows removed before the last launch: `clearDeletedRecords`, which the app runs at launch, empties their content.
    func removedRowsBeforeLaunch(now: Date) throws -> (active: FDSeedStorageConversation, removed: FDSeedStorageConversation) {
        let day: TimeInterval = 86400
        var t = now.addingTimeInterval(-14 * day)
        func tick(_ seconds: TimeInterval = 11) -> Date {
            t = t.addingTimeInterval(seconds)
            return t
        }
        let removedAt = now.addingTimeInterval(-9 * day)
        let conv = factory.conversation(title: "Seed removed-rows", creation: t, modelId: modelID)
        var messages: [Message] = []
        var attachments: [Attachment] = []
        messages.append(factory.message(conv.id, .system, at: tick(1), document: "You are a helpful assistant."))
        messages.append(factory.message(conv.id, .user, at: tick(), document: "[seed:removed-rows] First question, kept."))
        messages.append(factory.message(conv.id, .assistant, at: tick(), document: "First answer, removed on its own nine days ago.", reasoning: "short", thinking: 1, metadata: ["model_id": modelID], removedAt: removedAt))
        let second = factory.message(conv.id, .user, at: tick(), document: "[seed:removed-rows] Second question with a picture, kept.")
        messages.append(second)
        let picture = FDSeedMedia.photoJPEG(seed: 51, width: 320, height: 240, label: "kept")
        attachments.append(factory.attachment(second.id, type: "image", name: "Image", at: second.creation, image: picture, preview: picture))
        messages.append(factory.message(conv.id, .assistant, at: tick(), document: "Second answer, kept.", metadata: ["model_id": modelID]))
        let third = factory.message(conv.id, .user, at: tick(), document: "[seed:removed-rows] Third question, removed with what follows.", removedAt: removedAt)
        messages.append(third)
        attachments.append(factory.attachment(third.id, type: "text", name: "removed-notes.txt", at: third.creation, text: "These notes were removed with their message.", removedAt: removedAt))
        messages.append(factory.message(conv.id, .assistant, at: tick(), document: "Third answer, removed.", metadata: ["model_id": modelID], removedAt: removedAt))

        let gone = now.addingTimeInterval(-12 * day)
        var g = now.addingTimeInterval(-20 * day)
        func gtick() -> Date {
            g = g.addingTimeInterval(13)
            return g
        }
        let removedConv = factory.conversation(title: "Seed removed-conversation-cleared", creation: g, icon: FDSeedRowFactory.icon("\u{1F5D1}\u{FE0F}"), modelId: modelID, removedAt: gone)
        messages.append(factory.message(removedConv.id, .system, at: gtick(), document: "You are a helpful assistant.", removedAt: gone))
        let removedUser = factory.message(removedConv.id, .user, at: gtick(), document: "[seed:removed-conversation-cleared] A conversation deleted twelve days ago.", removedAt: gone)
        messages.append(removedUser)
        let removedPicture = FDSeedMedia.photoJPEG(seed: 52, width: 320, height: 240, label: "gone")
        attachments.append(factory.attachment(removedUser.id, type: "image", name: "Image", at: removedUser.creation, image: removedPicture, preview: removedPicture, removedAt: gone))
        messages.append(factory.message(removedConv.id, .assistant, at: gtick(), document: "This reply went with its conversation.", metadata: ["model_id": modelID], removedAt: gone))
        try FDSeedRowFactory.insert(into: storage, conversations: [conv, removedConv], messages: messages, attachments: attachments)
        let commit = "clearDeletedRecords (Storage.swift) and clearRemovedContent (Storage+RemovedContent.swift): at launch, rows removed within 30 days keep identity, dates and removed but lose their content"
        return (
            .init(id: conv.id, scenario: "removed-rows", sourceCommits: [commit], notes: ["Rows removed 9 days ago, emptied by the launch clean-up; rows removed 1 day ago (added at the end of the run) keep their content."]),
            .init(id: removedConv.id, scenario: "removed-conversation-cleared", sourceCommits: [commit], notes: ["Removed 12 days ago with its messages and attachment, then emptied by the launch clean-up."]),
        )
    }

    /// Rows removed after the last launch, still holding their content.
    func removedRowsAfterLaunch(now: Date, activeConversation: String) throws -> FDSeedStorageConversation {
        let day: TimeInterval = 86400
        var t = now.addingTimeInterval(-1 * day - 3600)
        func tick(_ seconds: TimeInterval = 17) -> Date {
            t = t.addingTimeInterval(seconds)
            return t
        }
        let removedAt = now.addingTimeInterval(-1 * day)
        var messages: [Message] = []
        var attachments: [Attachment] = []
        messages.append(factory.message(activeConversation, .user, at: tick(), document: "[seed:removed-rows] Fourth question, kept."))
        messages.append(factory.message(activeConversation, .assistant, at: tick(), document: "Fourth answer, kept.", metadata: ["model_id": modelID]))
        let fifth = factory.message(activeConversation, .user, at: tick(), document: "[seed:removed-rows] Fifth question with a picture, removed yesterday with its reply.", removedAt: removedAt)
        messages.append(fifth)
        let picture = FDSeedMedia.alphaPNG(seed: 53, side: 160, label: "late")
        attachments.append(factory.attachment(fifth.id, type: "image", name: "Image", at: fifth.creation, image: picture, preview: picture, removedAt: removedAt))
        messages.append(factory.message(activeConversation, .assistant, at: tick(), document: "Fifth answer, removed yesterday; its content is still here.", reasoning: "kept reasoning", thinking: 2, metadata: ["model_id": modelID], removedAt: removedAt))

        let gone = now.addingTimeInterval(-2 * day)
        var g = now.addingTimeInterval(-3 * day)
        func gtick() -> Date {
            g = g.addingTimeInterval(13)
            return g
        }
        let removedConv = factory.conversation(title: "Seed removed-conversation-kept", creation: g, icon: FDSeedRowFactory.icon("\u{1F4E6}"), modelId: modelID, removedAt: gone)
        messages.append(factory.message(removedConv.id, .system, at: gtick(), document: "You are a helpful assistant.", removedAt: gone))
        let user = factory.message(removedConv.id, .user, at: gtick(), document: "[seed:removed-conversation-kept] A conversation deleted two days ago.", removedAt: gone)
        messages.append(user)
        attachments.append(factory.attachment(user.id, type: "text", name: "draft.txt", at: user.creation, text: "Draft text that was removed with the conversation.", suffix: "draft.txt", removedAt: gone))
        messages.append(factory.message(removedConv.id, .assistant, at: gtick(), document: "This reply is removed but not emptied yet.", metadata: ["model_id": modelID], removedAt: gone))
        try FDSeedRowFactory.insert(into: storage, conversations: [removedConv], messages: messages, attachments: attachments)
        return .init(
            id: removedConv.id, scenario: "removed-conversation-kept",
            sourceCommits: ["Storage.conversationRemove / messageMarkDelete shape: removed = 1 and modified = removal time, content kept until the next launch clean-up"],
            notes: ["Removed 2 days ago, after the last launch clean-up, so its content is still present."],
        )
    }
}
