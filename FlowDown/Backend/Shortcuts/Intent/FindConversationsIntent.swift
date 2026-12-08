import AppIntents
import Foundation
import Storage

struct FindConversationsIntent: AppIntent {
    static var title: LocalizedStringResource {
        "Find Conversations"
    }

    static var description: IntentDescription {
        IntentDescription(
            LocalizedStringResource("Search conversations by keyword and return matching conversation items for use in later actions."),
            categoryName: LocalizedStringResource("Conversations"),
        )
    }

    static var authenticationPolicy: IntentAuthenticationPolicy {
        .requiresAuthentication
    }

    @Parameter(
        title: "Keyword",
        default: "",
        requestValueDialog: "Enter a keyword to search for, or leave empty to return recent conversations.",
    )
    var keyword: String

    @Parameter(title: "Result Limit", default: 5, requestValueDialog: "How many conversations should be returned?")
    var resultLimit: Int

    static var parameterSummary: some ParameterSummary {
        Summary("Find conversations matching \(\.$keyword)") {
            \.$resultLimit
        }
    }

    func perform() async throws -> some IntentResult & ReturnsValue<[ShortcutsEntities.ConversationEntity]> & ProvidesDialog {
        try ShortcutEnvironmentGuard.ensureBootstrapped()

        let sanitizedKeyword = keyword.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let entities = await MainActor.run {
            SearchConversationsIntentHelper.matchingConversations(
                keyword: sanitizedKeyword,
                maxResults: resultLimit,
            ).map { ShortcutsEntities.ConversationEntity(conversation: $0) }
        }

        if entities.isEmpty {
            let emptyDialog = String(localized: "No conversations found.")
            return .result(value: [], dialog: IntentDialog(.init(stringLiteral: emptyDialog)))
        }

        let summaryFormat = String(localized: "%d conversation(s) matched your criteria.")
        let dialogMessage = String(format: summaryFormat, entities.count)
        return .result(value: entities, dialog: IntentDialog(.init(stringLiteral: dialogMessage)))
    }
}
