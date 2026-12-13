import ChatClientKit
import ConfigurableKit
import Foundation
import Storage

final class MTReadConversationTool: ConversationModelTool, @unchecked Sendable {
    struct Request: Equatable {
        let conversationID: Conversation.ID
        let mode: ConversationReadMode
        let offset: Int
        let maxLength: Int
        let includeReasoning: Bool
    }

    var toolName: String { "read_conversation" }
    var toolDescription: String {
        """
        Read the text of one of the user's saved conversations in this app, using an id from list_conversations or search_conversations. Returns text only: attachments appear as file names, and reasoning is left out unless include_reasoning is true.
        mode "last_reply" returns only the latest assistant reply, "all" (default) returns the transcript from the start, and "paged" returns max_length characters starting at offset. One call returns at most 64 KB; when there is more, the result tells you which offset to pass next.
        """
    }
    var parameters: [ModelToolParameter] {
        [
            .str("conversation_id", "Conversation id, or its flowdown://conversation/ link.", required: true),
            .choices("mode", ConversationReadMode.allCases.map(\.rawValue), "What to read (default: all)."),
            .int("offset", "Character offset to start reading from (default: 0, must be >= 0)."),
            .int("max_length", "Maximum characters to return (default: 24000 in paged mode, otherwise as much as fits; range: 1000 to 60000)."),
            .bool("include_reasoning", "Whether to include the assistant's reasoning (default: false)."),
        ]
    }
    static var controlObject: ConfigurableObject {
        toggleObject("text.bubble", "Read Conversation", "Allows LLM to read the text of your conversations.", "wiki.qaq.ModelTools.ReadConversationTool.enabled")
    }

    func approvalSummary(for arguments: ModelToolArguments) async -> String? {
        guard let request = try? Self.parse(arguments), let conversation = sdb.conversationWith(identifier: request.conversationID) else { return nil }
        return String(localized: "Conversation: \(ConversationToolsShared.clippedTitle(conversation.title))")
    }

    func execute(_ arguments: ModelToolArguments, context _: ModelToolContext) async throws -> ModelToolOutput {
        let request = try Self.parse(arguments)
        let text = try await ConversationToolsShared.runDetached {
            guard let conversation = sdb.conversationWith(identifier: request.conversationID) else { throw Self.notFoundError() }
            let messages = ConversationArchive.chatMessageTexts(in: conversation.id, includesReasoning: request.includeReasoning, hidesEmptyAndFailedReplies: true)
            let attachments = sdb.attachmentNames(forMessages: messages.map(\.id))
            return Self.render(digest: ConversationDigest(conversation: conversation, messages: messages), messages: messages, attachmentNames: attachments, request: request).output
        }
        return ModelToolOutput(text: text)
    }

    static func notFoundError() -> NSError {
        ModelToolError.failure(String(localized: "Conversation not found. It may have been deleted."))
    }

    static func parse(_ arguments: ModelToolArguments) throws -> Request {
        try arguments.requireObject()
        let rawID = try arguments.requireNonEmpty("conversation_id", error: String(localized: "conversation_id is required."))
        guard let conversationID = ConversationLink.conversationID(fromArgument: rawID) else { throw notFoundError() }
        let mode: ConversationReadMode
        if let rawMode = arguments.nonEmptyString("mode") {
            guard let parsed = ConversationReadMode(rawValue: rawMode.lowercased()) else {
                throw ModelToolError.invalidArguments(String(localized: "Invalid mode. Use \"last_reply\", \"all\", or \"paged\"."))
            }
            mode = parsed
        } else {
            mode = .all
        }
        let offset = try arguments.presentInt("offset", min: 0, error: String(localized: "offset must be an integer 0 or greater.")) ?? 0
        let range = ConversationReader.lengthRange
        let fallback = mode == .paged ? ConversationReader.defaultPagedLength : range.upperBound
        let maxLength = try arguments.presentInt("max_length", error: String(localized: "max_length must be an integer."))
            .map { min(max($0, range.lowerBound), range.upperBound) } ?? fallback
        let includeReasoning = try ConversationToolsShared.boolArgument(
            arguments, "include_reasoning", default: false, error: String(localized: "include_reasoning must be a boolean."),
        )
        return Request(conversationID: conversationID, mode: mode, offset: offset, maxLength: maxLength, includeReasoning: includeReasoning)
    }

    static func render(
        digest: ConversationDigest, messages: [MessageTextRecord], attachmentNames: [Message.ID: [String]], request: Request, timeZone: TimeZone = .current,
    ) -> (output: String, slice: ConversationTextSlice) {
        let text: String
        var emptyNote: String?
        switch request.mode {
        case .lastReply:
            text = ConversationArchive.latestReply(in: messages, includesReasoning: request.includeReasoning) ?? ""
            if text.isEmpty { emptyNote = "This conversation has no assistant reply yet." }
        case .all, .paged:
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = timeZone
            formatter.dateFormat = "yyyy-MM-dd HH:mm"
            text = ConversationArchive.transcript(
                title: "", messages: messages,
                options: .init(includesReasoning: request.includeReasoning, attachmentNames: attachmentNames, dateFormatter: formatter),
            )
            if messages.isEmpty { emptyNote = "This conversation has no messages yet." }
        }
        return ConversationReader.render(
            digest: digest, mode: request.mode, text: text, offset: request.offset, maxCharacters: request.maxLength,
            emptyNote: emptyNote, timeZone: timeZone,
        )
    }
}
