//
//  CreateNewConversationIntent.swift
//  FlowDown
//
//  Created by qaq on 12/11/2025.
//

import AppIntents
import Foundation
import Storage
import UIKit

struct CreateNewConversationIntent: AppIntent {
    static var title: LocalizedStringResource {
        "Create New Conversation"
    }

    static var description: IntentDescription {
        IntentDescription(
            LocalizedStringResource("Create a new conversation with an optional model, template, or title, and optionally switch to it."),
            categoryName: LocalizedStringResource("Conversations"),
        )
    }

    @available(iOS 26.0, macCatalyst 26.0, *)
    static var supportedModes: IntentModes {
        [.background, .foreground(.dynamic)]
    }

    @Parameter(title: "Switch to Conversation", default: false)
    var switchToConversation: Bool

    @Parameter(
        title: "Model",
        description: "Optional model to assign to the new conversation.",
        default: nil,
    )
    var model: ShortcutsEntities.ModelEntity?

    @Parameter(title: "Template", default: nil)
    var template: ShortcutsEntities.ChatTemplateEntity?

    @Parameter(title: "Title", default: nil)
    var title: String?

    static var parameterSummary: some ParameterSummary {
        Summary("Create a new conversation") {
            \.$model
            \.$template
            \.$title
            \.$switchToConversation
        }
    }

    func perform() async throws -> some IntentResult & ReturnsValue<ShortcutsEntities.ConversationEntity> {
        try ShortcutEnvironmentGuard.ensureBootstrapped()

        let trimmedTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty

        let conversation: Conversation = try await MainActor.run {
            let validatedModelID: ModelManager.ModelIdentifier?
            if let model {
                guard ShortcutsModelCatalog.isModelAvailable(model.id) else {
                    throw ShortcutError.modelUnavailable
                }
                validatedModelID = model.id
            } else {
                validatedModelID = nil
            }

            let resolvedTemplate: ChatTemplate?
            if let template {
                guard let found = ChatTemplateManager.shared.template(for: template.id) else {
                    throw ShortcutError.templateUnavailable
                }
                resolvedTemplate = found
            } else {
                resolvedTemplate = nil
            }

            if let resolvedTemplate {
                let identifier = ChatTemplateManager.shared.createConversationFromTemplate(resolvedTemplate)
                if validatedModelID != nil || trimmedTitle != nil {
                    ConversationManager.shared.editConversation(identifier: identifier) { conv in
                        if let validatedModelID {
                            conv.update(\.modelId, to: validatedModelID)
                        }
                        if let trimmedTitle {
                            conv.update(\.title, to: trimmedTitle)
                            conv.update(\.shouldAutoRename, to: false)
                        }
                    }
                }
                guard let created = sdb.conversationWith(identifier: identifier) else {
                    throw ShortcutUtilitiesError.conversationNotFound
                }
                return created
            } else {
                return ConversationManager.shared.createNewConversation({ conv in
                    if let validatedModelID {
                        conv.update(\.modelId, to: validatedModelID)
                    }
                    if let trimmedTitle {
                        conv.update(\.title, to: trimmedTitle)
                        conv.update(\.shouldAutoRename, to: false)
                    }
                }, autoSelect: false)
            }
        }

        if switchToConversation {
            let shouldRequestForeground = await MainActor.run {
                UIApplication.shared.applicationState != .active
            }
            if shouldRequestForeground {
                if #available(iOS 26.0, macCatalyst 26.0, *) {
                    try? await continueInForeground(alwaysConfirm: false)
                }
            }
            await MainActor.run {
                ChatSelection.shared.select(conversation.id, options: [.collapseSidebar, .focusEditor])
            }
        }

        Logger.app.infoFile("created new conversation via shortcut: \(conversation.id)")
        let entity = ShortcutsEntities.ConversationEntity(conversation: conversation)
        return .result(value: entity)
    }
}
