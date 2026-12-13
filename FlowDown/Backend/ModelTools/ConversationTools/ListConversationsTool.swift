import ChatClientKit
import ConfigurableKit
import Foundation
import Storage

final class MTListConversationsTool: ConversationModelTool, @unchecked Sendable {
    struct Request: Equatable {
        let limit: Int
        let includeCurrent: Bool
        let favoritesOnly: Bool
    }

    var toolName: String { "list_conversations" }
    var toolDescription: String {
        """
        List the user's saved conversations in this app, most recently active first, with title, last active time, message count, a summary when one exists, and a link that opens each one.
        The current conversation is left out unless include_current is true, so the first result is the neighbouring conversation: the one the user used most recently besides this one. Start there when the user refers to "the other chat", "the previous conversation", or "next door", then read it with read_conversation.
        """
    }
    var parameters: [ModelToolParameter] {
        [
            .int("limit", "Maximum conversations to return (default: 10, range: 1 to 50)."),
            .bool("include_current", "Whether to include the current conversation (default: false)."),
            .bool("favorites_only", "Only return conversations the user marked as favorite (default: false)."),
        ]
    }
    static var controlObject: ConfigurableObject {
        toggleObject("bubble.left.and.bubble.right", "List Conversations", "Allows LLM to see your recent conversations.", "wiki.qaq.ModelTools.ListConversationsTool.enabled")
    }

    func execute(_ arguments: ModelToolArguments, context: ModelToolContext) async throws -> ModelToolOutput {
        let request = try Self.parse(arguments)
        let currentID = ConversationToolsShared.currentConversationID(context)
        let text = try await ConversationToolsShared.runDetached {
            let selected = ConversationRecents.select(
                ConversationToolsShared.loadDigests(), currentID: currentID,
                includeCurrent: request.includeCurrent, favoritesOnly: request.favoritesOnly, limit: request.limit,
            )
            var summaries: [Conversation.ID: String] = [:]
            for digest in selected { summaries[digest.id] = ConversationToolsShared.summary(for: digest.id) }
            return Self.format(selected, summaries: summaries, request: request, currentID: currentID)
        }
        return ModelToolOutput(text: text)
    }

    static func parse(_ arguments: ModelToolArguments) throws -> Request {
        try arguments.requireObject()
        return try Request(
            limit: ConversationToolsShared.limitArgument(arguments, default: ConversationRecents.defaultLimit, range: ConversationRecents.limitRange),
            includeCurrent: ConversationToolsShared.boolArgument(arguments, "include_current", default: false, error: String(localized: "include_current must be a boolean.")),
            favoritesOnly: ConversationToolsShared.boolArgument(arguments, "favorites_only", default: false, error: String(localized: "favorites_only must be a boolean.")),
        )
    }

    static func format(
        _ digests: [ConversationDigest], summaries: [Conversation.ID: String], request: Request, currentID: Conversation.ID?, timeZone: TimeZone = .current,
    ) -> String {
        guard !digests.isEmpty else {
            return request.favoritesOnly ? "No favorite conversations with messages were found." : "No other conversations with messages were found."
        }
        var intro = "Saved conversations, most recently active first"
        intro += request.includeCurrent ? "." : " (the current conversation is not included). The first one is the neighbouring conversation."
        var sections = [intro]
        for (index, digest) in digests.enumerated() {
            var lines = ["\(index + 1). \(ConversationToolsShared.clippedTitle(digest.title))"]
            if digest.id == currentID { lines[0] += " (current conversation)" }
            lines += ConversationToolsShared.describe(digest, timeZone: timeZone)
            if let summary = summaries[digest.id] { lines.append("summary: \(summary)") }
            sections.append(lines.joined(separator: "\n"))
        }
        sections.append(ConversationToolsShared.linkInstruction)
        return sections.joined(separator: "\n\n")
    }
}
