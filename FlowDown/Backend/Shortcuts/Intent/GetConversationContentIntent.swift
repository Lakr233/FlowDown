import AppIntents
import Foundation
import Storage

enum ConversationContentMode: String, AppEnum, CaseIterable {
    case latestReply
    case fullTranscript

    static var typeDisplayRepresentation: TypeDisplayRepresentation {
        TypeDisplayRepresentation(name: LocalizedStringResource("Content Mode"))
    }

    static var caseDisplayRepresentations: [ConversationContentMode: DisplayRepresentation] {
        [
            .latestReply: DisplayRepresentation(title: LocalizedStringResource("Latest Reply")),
            .fullTranscript: DisplayRepresentation(title: LocalizedStringResource("Full Transcript")),
        ]
    }
}

struct GetConversationContentIntent: AppIntent {
    static var title: LocalizedStringResource {
        "Get Conversation Content"
    }

    static var description: IntentDescription {
        IntentDescription(
            LocalizedStringResource("Read the latest reply or the full transcript of a selected conversation."),
            categoryName: LocalizedStringResource("Conversations"),
        )
    }

    static var authenticationPolicy: IntentAuthenticationPolicy {
        .requiresAuthentication
    }

    @Parameter(title: "Conversation")
    var conversation: ShortcutsEntities.ConversationEntity

    @Parameter(title: "Mode", default: .latestReply)
    var mode: ConversationContentMode

    static var parameterSummary: some ParameterSummary {
        Summary("Get \(\.$mode) from \(\.$conversation)")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        try ShortcutEnvironmentGuard.ensureBootstrapped()

        let conversationID = conversation.id
        let record = try await MainActor.run { () -> Conversation in
            guard let found = sdb.conversationWith(identifier: conversationID) else {
                throw ShortcutUtilitiesError.conversationNotFound
            }
            return found
        }

        let content: String
        let dialogText: String
        switch mode {
        case .latestReply:
            content = try ShortcutUtilities.latestReply(for: record)
            dialogText = String(localized: "Returned the latest reply.")
        case .fullTranscript:
            content = try ShortcutUtilities.conversationTranscript(for: record)
            dialogText = String(localized: "Returned the full conversation transcript.")
        }

        let dialog = IntentDialog(.init(stringLiteral: dialogText))
        return .result(value: content, dialog: dialog)
    }
}
