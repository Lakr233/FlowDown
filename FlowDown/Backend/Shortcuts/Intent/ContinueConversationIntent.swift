import AppIntents
import ChatClientKit
import Foundation
import Storage

struct ContinueConversationIntent: AppIntent {
    static var title: LocalizedStringResource {
        "Continue Conversation"
    }

    static var description: IntentDescription {
        IntentDescription(
            LocalizedStringResource("Send a follow-up message in an existing conversation and return the model's reply. Shortcuts time out after about 30 seconds, so choose a fast model without heavy reasoning."),
            categoryName: LocalizedStringResource("Conversations"),
        )
    }

    static var authenticationPolicy: IntentAuthenticationPolicy {
        .requiresAuthentication
    }

    @Parameter(title: "Conversation")
    var conversation: ShortcutsEntities.ConversationEntity

    @Parameter(title: "Message", default: "", requestValueDialog: "What message do you want to send?")
    var message: String

    @Parameter(
        title: "Model",
        description: "Optional model override. Defaults to the conversation's model or the app default. Shortcuts time out after about 30 seconds, so choose a fast model without heavy reasoning.",
        default: nil,
    )
    var model: ShortcutsEntities.ModelEntity?

    @Parameter(title: "Images", default: nil)
    var images: [IntentFile]?

    @Parameter(title: "Audio", default: nil)
    var audio: IntentFile?

    @Parameter(title: "Text Files", default: nil)
    var attachments: [IntentFile]?

    @Parameter(
        title: "Allow Web Reader",
        description: "Allow the model to fetch and read web pages from links when supported. May increase response time.",
        default: false,
    )
    var webSearch: Bool

    static var parameterSummary: some ParameterSummary {
        When(\.$model, .hasAnyValue) {
            Summary("Send \(\.$message) in \(\.$conversation) with the selected model") {
                \.$conversation
                \.$message
                \.$model
                \.$images
                \.$audio
                \.$attachments
                \.$webSearch
            }
        } otherwise: {
            Summary("Send \(\.$message) in \(\.$conversation)") {
                \.$conversation
                \.$message
                \.$model
                \.$images
                \.$audio
                \.$attachments
                \.$webSearch
            }
        }
    }

    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        try ShortcutEnvironmentGuard.ensureBootstrapped()

        let conversationID = conversation.id
        let (record, session): (Conversation, ConversationSession) = try await MainActor.run {
            guard let record = sdb.conversationWith(identifier: conversationID) else {
                throw ShortcutUtilitiesError.conversationNotFound
            }
            let session = ConversationSessionManager.shared.session(for: record.id)
            return (record, session)
        }

        let dependencies = InferenceIntentHandler.defaultDependencies
        let effectiveModelEntity: ShortcutsEntities.ModelEntity? = await MainActor.run {
            if let model {
                return model
            }
            if let storedModelID = record.modelId?.trimmingCharacters(in: .whitespacesAndNewlines),
               !storedModelID.isEmpty,
               ShortcutsModelCatalog.isModelAvailable(storedModelID)
            {
                return ShortcutsEntities.ModelEntity(
                    id: storedModelID,
                    displayName: ModelManager.shared.modelName(identifier: storedModelID),
                    source: .cloud,
                )
            }
            return nil
        }

        let resolvedModelID = try await MainActor.run {
            try dependencies.resolveModelIdentifier(effectiveModelEntity)
        }
        let modelCapabilities = await MainActor.run {
            dependencies.modelCapabilities(resolvedModelID)
        }

        var priorMessages: [ChatRequestBody.Message] = []
        await session.buildInitialRequestMessages(
            &priorMessages,
            modelCapabilities,
            contextPlacement: ConversationSystemPromptBuilder.contextPlacement(for: resolvedModelID),
        )

        let execution = try await InferenceIntentHandler.executeDetailed(
            model: effectiveModelEntity,
            message: message,
            images: images ?? [],
            audio: audio,
            attachments: attachments ?? [],
            priorMessages: priorMessages,
            includeAttachmentsInResult: true,
            options: .init(
                allowsImages: true,
                allowsAudio: true,
                allowsAttachments: true,
                enableWebReader: webSearch,
                saveToConversation: false,
            ),
            dependencies: dependencies,
        )

        let trimmedUserMessage = message.trimmingCharacters(in: .whitespacesAndNewlines)
        await MainActor.run {
            let userContent = trimmedUserMessage.isEmpty
                ? String(localized: "Attachment shared via Shortcut.")
                : trimmedUserMessage

            let userMessageObject = session.appendNewMessage(role: .user) {
                $0.update(\.document, to: userContent)
            }
            if !execution.attachments.isEmpty {
                session.addAttachments(execution.attachments, to: userMessageObject)
            }

            session.appendNewMessage(role: .assistant) {
                $0.update(\.document, to: execution.persistedDocument)
                if !execution.reasoning.isEmpty {
                    $0.update(\.reasoningContent, to: execution.reasoning)
                }
            }

            session.applyFallbackTitleIfNeeded()
            session.save()
            session.notifyMessagesDidChange()
        }

        let dialog = IntentDialog(.init(stringLiteral: execution.response))
        return .result(value: execution.response, dialog: dialog)
    }
}
