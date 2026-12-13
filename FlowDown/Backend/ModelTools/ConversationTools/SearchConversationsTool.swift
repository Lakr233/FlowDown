import ChatClientKit
import ConfigurableKit
import Foundation
import Storage

final class MTSearchConversationsTool: ConversationModelTool, @unchecked Sendable {
    struct Request: Equatable {
        let query: String
        let terms: [String]
        let limit: Int
        let includeCurrent: Bool
    }

    var toolName: String { "search_conversations" }
    var toolDescription: String {
        """
        Search the user's saved conversations in this app by keyword, across titles and message text. Returns matching conversations, most recently active first, each with up to 3 matching excerpts with the surrounding text, who said it and when, a link that opens the conversation, and a link per excerpt that also scrolls to that message.
        Use short keywords in the language the conversation was likely held in; separate several keywords with spaces to require all of them. The current conversation is skipped unless include_current is true. Pass a returned id to read_conversation to read more.
        """
    }
    var parameters: [ModelToolParameter] {
        [
            .str("query", "Keywords to look for (case-insensitive). Separate several with spaces; all of them must appear.", required: true),
            .int("limit", "Maximum conversations to return (default: 5, range: 1 to 20)."),
            .bool("include_current", "Whether to include the current conversation (default: false)."),
        ]
    }
    static var controlObject: ConfigurableObject {
        toggleObject("magnifyingglass", "Search Conversations", "Allows LLM to search your conversations by keyword.", "wiki.qaq.ModelTools.SearchConversationsTool.enabled")
    }

    func approvalSummary(for arguments: ModelToolArguments) async -> String? {
        (try? Self.parse(arguments)).map { String(localized: "Search: \($0.query)") }
    }

    func execute(_ arguments: ModelToolArguments, context: ModelToolContext) async throws -> ModelToolOutput {
        let request = try Self.parse(arguments)
        let currentID = ConversationToolsShared.currentConversationID(context)
        let text = try await ConversationToolsShared.runDetached {
            let outcome = ConversationSearch.search(
                ConversationToolsShared.loadDigests(), terms: request.terms, currentID: currentID,
                includeCurrent: request.includeCurrent, limit: request.limit,
                messages: { ConversationArchive.chatMessageTexts(in: $0, includesReasoning: false, hidesEmptyAndFailedReplies: true) },
            )
            try Task.checkCancellation()
            return Self.format(outcome, request: request)
        }
        return ModelToolOutput(text: text)
    }

    static func parse(_ arguments: ModelToolArguments) throws -> Request {
        try arguments.requireObject()
        let query = try arguments.requireNonEmpty("query", error: String(localized: "query is required."))
        return try Request(
            query: query, terms: ConversationSearch.terms(from: query),
            limit: ConversationToolsShared.limitArgument(arguments, default: ConversationSearch.defaultLimit, range: ConversationSearch.limitRange),
            includeCurrent: ConversationToolsShared.boolArgument(arguments, "include_current", default: false, error: String(localized: "include_current must be a boolean.")),
        )
    }

    static func format(_ outcome: ConversationSearchOutcome, request: Request, timeZone: TimeZone = .current) -> String {
        let scope = request.includeCurrent ? "" : ", not counting the current conversation"
        guard !outcome.matches.isEmpty else {
            var text = "No conversations matched \"\(request.query)\" (searched \(outcome.scannedConversations) of \(outcome.totalConversations) conversations\(scope))."
            text += outcome.stoppedEarly ? " The search stopped early to stay responsive; try more specific keywords." : " Try other or fewer keywords."
            return text
        }
        var sections = ["Conversations matching \"\(request.query)\", most recently active first:"]
        for (index, match) in outcome.matches.enumerated() {
            var lines = ["\(index + 1). \(ConversationToolsShared.clippedTitle(match.digest.title))"]
            lines += ConversationToolsShared.describe(match.digest, timeZone: timeZone)
            if match.titleMatched { lines.append("title matches: yes") }
            if match.matchingMessages > 0 {
                lines.append("matching messages: \(match.matchingMessages)" + (match.matchingMessages > match.hits.count ? " (showing the latest \(match.hits.count))" : ""))
                for hit in match.hits {
                    let role = hit.role == .user ? "user" : "assistant"
                    lines.append("- [\(role), \(ConversationToolsShared.timestamp(hit.creation, timeZone: timeZone))] \(hit.snippet)")
                    lines.append("  message link: \(match.digest.link(toMessage: hit.messageID))")
                }
            }
            sections.append(lines.joined(separator: "\n"))
        }
        var footer = "Searched \(outcome.scannedConversations) of \(outcome.totalConversations) conversations\(scope)."
        if outcome.stoppedEarly {
            footer += " The search stopped early to stay responsive, so older conversations were not checked."
        } else if outcome.matches.count >= request.limit, outcome.scannedConversations < outcome.totalConversations {
            footer += " Older conversations may match too; raise limit to see them."
        }
        sections.append(footer)
        sections.append(ConversationToolsShared.messageLinkInstruction)
        return sections.joined(separator: "\n\n")
    }
}
