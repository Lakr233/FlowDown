//
//  ShowAndSendConversationIntent.swift
//  FlowDown
//
//  Created by qaq on 12/11/2025.
//

import AppIntents
import Foundation
import Storage

struct ShowAndSendConversationIntent: AppIntent {
    static var title: LocalizedStringResource {
        "Show and Send Conversation"
    }

    static var description: IntentDescription {
        IntentDescription(
            LocalizedStringResource("Switch to a conversation and automatically send the message."),
            categoryName: LocalizedStringResource("Conversations"),
        )
    }

    static var openAppWhenRun: Bool {
        true
    }

    @Parameter(title: "Conversation")
    var conversation: ShortcutsEntities.ConversationEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Show \(\.$conversation) and send message")
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        try ShortcutEnvironmentGuard.ensureBootstrapped()

        let identifier = conversation.id

        try await MainActor.run {
            guard sdb.conversationWith(identifier: identifier) != nil else {
                Logger.app.errorFile("conversation not found: \(identifier)")
                throw ShortcutUtilitiesError.conversationNotFound
            }

            // Record the pending send deterministically so `ChatView` submits once
            // the conversation is mounted and ready (or immediately if already visible).
            ShortcutPendingSendCoordinator.shared.markPendingSend(for: identifier)
            ChatSelection.shared.select(identifier, options: [.collapseSidebar, .focusEditor])
        }

        let message = String(
            localized: "Switched to conversation and triggered send",
        )
        let dialog = IntentDialog(.init(stringLiteral: message))
        return .result(dialog: dialog)
    }
}
