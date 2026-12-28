import AppIntents
import ChatClientKit
import Foundation
import Storage
import UIKit

enum ConversationContentMode: String, AppEnum, CaseIterable {
    case latestReply, fullTranscript

    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: LocalizedStringResource("Content Mode"))
    static let caseDisplayRepresentations: [ConversationContentMode: DisplayRepresentation] = [
        .latestReply: DisplayRepresentation(title: LocalizedStringResource("Latest Reply")),
        .fullTranscript: DisplayRepresentation(title: LocalizedStringResource("Full Transcript")),
    ]
}

struct SearchConversationsIntent: AppIntent {
    static let title: LocalizedStringResource = "Search Conversations"
    static let description = IntentDescription(LocalizedStringResource("Search saved conversations by keyword and return formatted summaries."), categoryName: LocalizedStringResource("Conversations"))
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @Parameter(title: "Keyword", default: "", requestValueDialog: "Enter a keyword to search for in your conversations. Leave empty to return recent conversations.") var keyword: String
    @Parameter(title: "Result Limit", default: 5, requestValueDialog: "How many results should we return?") var resultLimit: Int

    static var parameterSummary: some ParameterSummary {
        Summary("Search saved conversations by \(\.$keyword)") { \.$resultLimit }
    }

    func perform() async throws -> some IntentResult & ReturnsValue<[String]> & ProvidesDialog {
        try ShortcutEnvironmentGuard.ensureBootstrapped()
        try await ShortcutEnvironmentGuard.conversationsListed()
        let keyword = keyword.nilIfEmpty
        let limit = resultLimit
        let results = await Task.detached(priority: .userInitiated) {
            ConversationSearchHelper.searchSummaries(keyword: keyword, maxResults: limit)
        }.value
        if results.isEmpty {
            let fallback = String(localized: "No conversations found.")
            return .result(value: [fallback], dialog: .verbatim(fallback))
        }
        return .result(value: results, dialog: ConversationSearchHelper.countDialog(results.count))
    }
}

struct FindConversationsIntent: AppIntent {
    static let title: LocalizedStringResource = "Find Conversations"
    static let description = IntentDescription(LocalizedStringResource("Search conversations by keyword and return matching conversation items for use in later actions."), categoryName: LocalizedStringResource("Conversations"))
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @Parameter(title: "Keyword", default: "", requestValueDialog: "Enter a keyword to search for, or leave empty to return recent conversations.") var keyword: String
    @Parameter(title: "Result Limit", default: 5, requestValueDialog: "How many conversations should be returned?") var resultLimit: Int

    static var parameterSummary: some ParameterSummary {
        Summary("Find conversations matching \(\.$keyword)") { \.$resultLimit }
    }

    func perform() async throws -> some IntentResult & ReturnsValue<[ShortcutsEntities.ConversationEntity]> & ProvidesDialog {
        try ShortcutEnvironmentGuard.ensureBootstrapped()
        try await ShortcutEnvironmentGuard.conversationsListed()
        let keyword = keyword.nilIfEmpty
        let limit = resultLimit
        let entities = await Task.detached(priority: .userInitiated) {
            ConversationSearchHelper.matchingConversations(keyword: keyword, maxResults: limit).map {
                ShortcutsEntities.ConversationEntity(conversation: $0)
            }
        }.value
        if entities.isEmpty { return .result(value: [], dialog: .verbatim(String(localized: "No conversations found."))) }
        return .result(value: entities, dialog: ConversationSearchHelper.countDialog(entities.count))
    }
}

struct ContinueConversationIntent: AppIntent {
    static let title: LocalizedStringResource = "Continue Conversation"
    static let description = IntentDescription(LocalizedStringResource("Send a follow-up message in an existing conversation and return the model's reply. Shortcuts time out after about 30 seconds, so choose a fast model without heavy reasoning."), categoryName: LocalizedStringResource("Conversations"))
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @Parameter(title: "Conversation") var conversation: ShortcutsEntities.ConversationEntity
    @Parameter(title: "Message", default: "", requestValueDialog: "What message do you want to send?") var message: String
    @Parameter(title: "Model", description: "Optional model override. Defaults to the conversation's model or the app default. Shortcuts time out after about 30 seconds, so choose a fast model without heavy reasoning.", default: nil) var model: ShortcutsEntities.ModelEntity?
    @Parameter(title: "Images", default: nil) var images: [IntentFile]?
    @Parameter(title: "Audio", default: nil) var audio: IntentFile?
    @Parameter(title: "Text Files", default: nil) var attachments: [IntentFile]?
    @Parameter(title: "Allow Web Reader", description: "Allow the model to fetch and read web pages from links when supported. May increase response time.", default: false) var webSearch: Bool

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
        try await ShortcutEnvironmentGuard.modelsLoaded()
        try await ShortcutEnvironmentGuard.conversationsListed()

        let conversationID = conversation.id
        let dependencies = InferenceIntentHandler.defaultDependencies
        let (session, listedModelID) = try await MainActor.run { () throws -> (ConversationSession, String?) in
            guard let record = ConversationManager.shared.conversation(identifier: conversationID) else { throw ShortcutUtilitiesError.conversationNotFound }
            return (ConversationSessionManager.shared.session(for: record.id), record.modelId?.nilIfEmpty)
        }

        // The 6.0 path (step 3, commit 3.5): the conversation's file opens off the main thread; its messages are read once
        // it is open.
        await session.waitUntilOpen()
        if let openFailure = await MainActor.run(body: { session.engine?.openFailureError(domain: "ShortcutUtilities") }) {
            throw openFailure
        }
        let (effectiveModel, resolvedModelID, capabilities) = try await MainActor.run { () throws -> (ShortcutsEntities.ModelEntity?, ModelManager.ModelIdentifier, Set<ModelCapabilities>) in
            // The choice is in the file: the list does not know it after a launch.
            let effectiveModel: ShortcutsEntities.ModelEntity? = model ?? (session.engine?.store.info.modelId ?? listedModelID).flatMap { storedID in
                ShortcutsModelCatalog.entity(forIdentifier: storedID)
            }
            let resolvedID = try dependencies.resolveModelIdentifier(effectiveModel)
            return (effectiveModel, resolvedID, dependencies.modelCapabilities(resolvedID))
        }
        var priorMessages: [ChatRequestBody.Message] = []
        // Copies: a reply may be streaming into the live rows on the main thread.
        let rows = await MainActor.run { session.conversationMessages.map(FDConvDisplayRows.snapshot(of:)) }
        await session.buildInitialRequestMessages(&priorMessages, capabilities, rows: rows, contextPlacement: ConversationSystemPromptBuilder.contextPlacement(for: resolvedModelID))

        let execution = try await InferenceIntentHandler.executeDetailed(
            model: effectiveModel,
            message: message,
            images: images ?? [],
            audio: audio,
            attachments: attachments ?? [],
            priorMessages: priorMessages,
            includeAttachmentsInResult: true,
            options: .init(allowsImages: true, allowsAudio: true, allowsAttachments: true, enableWebReader: webSearch),
            dependencies: dependencies,
        )

        // The data area may have been switched meanwhile: the conversation goes on in another session then.
        await ConversationManager.shared.conversationFilesListed()
        await MainActor.run {
            let isElsewhere = session.engine?.isDeleted == true && ConversationManager.shared.conversationExists(session.id)
            InferenceIntentHandler.appendShortcutExchange(
                to: isElsewhere ? ConversationSessionManager.shared.session(for: session.id) : session,
                userMessage: message.trimmingCharacters(in: .whitespacesAndNewlines),
                attachments: execution.attachments,
                response: execution.persistedDocument,
                reasoning: execution.reasoning,
                applyFallbackTitle: true,
            )
        }
        await InferenceIntentHandler.flushConversationFile(for: session.id)
        return .result(value: execution.response, dialog: .verbatim(execution.response))
    }
}

struct FillConversationMessageIntent: AppIntent {
    static let title: LocalizedStringResource = "Fill Conversation Message"
    static let description = IntentDescription(LocalizedStringResource("Add text, images, or audio to the rich editor's temporary storage for the selected conversation."), categoryName: LocalizedStringResource("Conversations"))

    @Parameter(title: "Conversation") var conversation: ShortcutsEntities.ConversationEntity
    @Parameter(title: "Text", default: "") var text: String
    @Parameter(title: "Images") var images: [IntentFile]?
    @Parameter(title: "Audio") var audio: IntentFile?

    static var parameterSummary: some ParameterSummary {
        Summary("Fill message for \(\.$conversation)") {
            \.$conversation
            \.$text
            \.$images
            \.$audio
        }
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        try ShortcutEnvironmentGuard.ensureBootstrapped()
        try await ShortcutEnvironmentGuard.conversationsListed()

        let identifier = conversation.id
        guard await MainActor.run(body: { ConversationManager.shared.conversationExists(identifier) }) else {
            throw ShortcutUtilitiesError.conversationNotFound
        }

        let trimmedText = text.nilIfEmpty
        let storage = TemporaryStorage(id: identifier)
        // Keep file I/O, image decoding, and audio transcoding off the main actor.
        let attachmentsToAppend = try await prepareAttachments(images: images, audio: audio, storage: storage)

        await MainActor.run {
            var editorObject = ConversationManager.shared.getRichEditorObject(identifier: identifier) ?? RichEditorView.Object()
            if let trimmedText {
                editorObject.text = editorObject.text.isEmpty ? trimmedText : editorObject.text + "\n" + trimmedText
            }
            if !attachmentsToAppend.isEmpty { editorObject.attachments.append(contentsOf: attachmentsToAppend) }
            if editorObject.options[.storagePrefix] == nil { editorObject.options[.storagePrefix] = .url(storage.storageDir) }
            ConversationManager.shared.setRichEditorObject(identifier: identifier, editorObject)
        }

        // Flush draft persistence synchronously so a background Shortcuts run never loses the draft to debounce.
        await ConversationManager.shared.saveRichEditorObjectsNow()
        await MainActor.run { NotificationCenter.default.post(name: NSNotification.Name("RefreshRichEditor"), object: identifier) }
        return .result(dialog: .verbatim(String(localized: "Message filled successfully")))
    }

    private func prepareAttachments(images: [IntentFile]?, audio: IntentFile?, storage: TemporaryStorage) async throws -> [RichEditorView.Object.Attachment] {
        var result: [RichEditorView.Object.Attachment] = []
        for file in images ?? [] {
            guard let data = try? ShortcutFileReader.readData(from: file), !data.isEmpty,
                  let attachment = await RichEditorView.Object.Attachment.makeImageAttachment(data: data, storage: storage)
            else { continue }
            result.append(attachment)
        }
        if let audio {
            let transcoded = try await ShortcutFileReader.transcodeAudio(from: audio, output: .mediumQualityM4A)
            let filename = audio.filename.nilIfEmpty ?? audio.fileURL?.lastPathComponent.nilIfEmpty
            result.append(try await RichEditorView.Object.Attachment.makeAudioAttachment(transcoded: transcoded, storage: storage, suggestedName: filename))
        }
        return result
    }
}

struct CreateNewConversationIntent: AppIntent {
    static let title: LocalizedStringResource = "Create New Conversation"
    static let description = IntentDescription(LocalizedStringResource("Create a new conversation with an optional model, template, or title, and optionally switch to it."), categoryName: LocalizedStringResource("Conversations"))

    @available(iOS 26.0, macCatalyst 26.0, *)
    static var supportedModes: IntentModes { [.background, .foreground(.dynamic)] }

    @Parameter(title: "Switch to Conversation", default: false) var switchToConversation: Bool
    @Parameter(title: "Model", description: "Optional model to assign to the new conversation.", default: nil) var model: ShortcutsEntities.ModelEntity?
    @Parameter(title: "Template", default: nil) var template: ShortcutsEntities.ChatTemplateEntity?
    @Parameter(title: "Title", default: nil) var title: String?

    static var parameterSummary: some ParameterSummary {
        Summary("Create a new conversation") {
            \.$model
            \.$template
            \.$title
            \.$switchToConversation
        }
    }

    func perform() async throws -> some IntentResult & ReturnsValue<ShortcutsEntities.ConversationEntity> {
        try await ShortcutEnvironmentGuard.modelsLoaded()
        if template != nil { try await ShortcutEnvironmentGuard.templatesLoaded() }
        try await ShortcutEnvironmentGuard.conversationsListed()
        let trimmedTitle = title?.nilIfEmpty

        let conversation = try await MainActor.run { () throws -> Conversation in
            let validatedModelID = try model.map { entity throws -> ModelManager.ModelIdentifier in
                guard let canonicalID = ShortcutsModelCatalog.canonicalAvailableIdentifier(entity.id) else { throw ShortcutError.modelUnavailable }
                return canonicalID
            }
            let resolvedTemplate = try template.map { entity throws -> ChatTemplate in
                guard let found = ChatTemplateManager.shared.template(for: entity.id) else { throw ShortcutError.templateUnavailable }
                return found
            }
            let applyOverrides: (Conversation) -> Void = { conv in
                if let validatedModelID { conv.update(\.modelId, to: validatedModelID) }
                if let trimmedTitle {
                    conv.update(\.title, to: trimmedTitle)
                    conv.update(\.shouldAutoRename, to: false)
                }
            }
            if let resolvedTemplate {
                let id = ChatTemplateManager.shared.createConversationFromTemplate(resolvedTemplate)
                if validatedModelID != nil || trimmedTitle != nil { ConversationManager.shared.editConversation(identifier: id) { applyOverrides($0) } }
                if let validatedModelID { ConversationManager.shared.chooseModel(validatedModelID, for: id) }
                guard let created = ConversationManager.shared.conversation(identifier: id) else { throw ShortcutUtilitiesError.conversationNotFound }
                return created
            }
            let created = ConversationManager.shared.createNewConversation(applyOverrides, autoSelect: false)
            if let validatedModelID { ConversationManager.shared.chooseModel(validatedModelID, for: created.id) }
            return created
        }

        // Wait for async package opening and flush queued file writes before returning in background mode (step 3,
        // commit 3.6; Ato 5757 H4).
        await InferenceIntentHandler.flushConversationFile(for: conversation.id)

        if switchToConversation {
            if await MainActor.run(body: { UIApplication.shared.applicationState != .active }) {
                if #available(iOS 26.0, macCatalyst 26.0, *) { try? await continueInForeground(alwaysConfirm: false) }
            }
            await MainActor.run { ChatSelection.shared.select(conversation.id, options: [.collapseSidebar, .focusEditor]) }
        }

        Logger.app.infoFile("created new conversation via shortcut: \(conversation.id)")
        return .result(value: ShortcutsEntities.ConversationEntity(conversation: conversation))
    }
}

struct GetConversationContentIntent: AppIntent {
    static let title: LocalizedStringResource = "Get Conversation Content"
    static let description = IntentDescription(LocalizedStringResource("Read the latest reply or the full transcript of a selected conversation."), categoryName: LocalizedStringResource("Conversations"))
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @Parameter(title: "Conversation") var conversation: ShortcutsEntities.ConversationEntity
    @Parameter(title: "Mode", default: .latestReply) var mode: ConversationContentMode

    static var parameterSummary: some ParameterSummary { Summary("Get \(\.$mode) from \(\.$conversation)") }

    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        try ShortcutEnvironmentGuard.ensureBootstrapped()
        try await ShortcutEnvironmentGuard.conversationsListed()
        let conversationID = conversation.id
        let record = try await MainActor.run { () -> Conversation in
            guard let found = ConversationManager.shared.conversation(identifier: conversationID) else { throw ShortcutUtilitiesError.conversationNotFound }
            return found
        }
        switch mode {
        case .latestReply:
            return .result(value: try await ShortcutUtilities.latestReplyAsync(for: record), dialog: .verbatim(String(localized: "Returned the latest reply.")))
        case .fullTranscript:
            return .result(value: try await ShortcutUtilities.conversationTranscriptAsync(for: record), dialog: .verbatim(String(localized: "Returned the full conversation transcript.")))
        }
    }
}

struct ShowConversationIntent: AppIntent {
    static let title: LocalizedStringResource = "Show Conversation"
    static let description = IntentDescription(LocalizedStringResource("Switch to a conversation without sending any messages."), categoryName: LocalizedStringResource("Conversations"))
    static let openAppWhenRun = true

    @Parameter(title: "Conversation") var conversation: ShortcutsEntities.ConversationEntity

    static var parameterSummary: some ParameterSummary { Summary("Show \(\.$conversation)") }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        try await selectConversation(id: conversation.id, triggerSend: false, dialog: String(localized: "Switched to conversation"))
    }
}

struct ShowAndSendConversationIntent: AppIntent {
    static let title: LocalizedStringResource = "Show and Send Conversation"
    static let description = IntentDescription(LocalizedStringResource("Switch to a conversation and automatically send the message."), categoryName: LocalizedStringResource("Conversations"))
    static let openAppWhenRun = true

    @Parameter(title: "Conversation") var conversation: ShortcutsEntities.ConversationEntity

    static var parameterSummary: some ParameterSummary { Summary("Show \(\.$conversation) and send message") }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        try await selectConversation(id: conversation.id, triggerSend: true, dialog: String(localized: "Switched to conversation and triggered send"))
    }
}

struct GetLatestConversationDetailsIntent: AppIntent {
    static let title: LocalizedStringResource = "Fetch Last Conversation"
    static let description = IntentDescription(LocalizedStringResource("Return the full document of the most recent conversation."), categoryName: LocalizedStringResource("Conversations"))
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    static var parameterSummary: some ParameterSummary { Summary("Fetch the latest conversation details") }

    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        try ShortcutEnvironmentGuard.ensureBootstrapped()
        try await ShortcutEnvironmentGuard.conversationsListed()
        let latest = try await MainActor.run { () -> Conversation in
            guard let found = ConversationManager.shared.usableConversations.first else {
                throw ShortcutUtilitiesError.conversationNotFound
            }
            return found
        }
        let transcript = try await ShortcutUtilities.conversationTranscriptAsync(for: latest)
        return .result(value: transcript, dialog: .verbatim(transcript))
    }
}

private func selectConversation(id: Conversation.ID, triggerSend: Bool, dialog: String) async throws -> some IntentResult & ProvidesDialog {
    try ShortcutEnvironmentGuard.ensureBootstrapped()
    try await ShortcutEnvironmentGuard.conversationsListed()
    try await MainActor.run {
        guard ConversationManager.shared.conversationExists(id) else {
            Logger.app.errorFile("conversation not found: \(id)")
            throw ShortcutUtilitiesError.conversationNotFound
        }
        if triggerSend { ShortcutPendingSendCoordinator.shared.markPendingSend(for: id) }
        ChatSelection.shared.select(id, options: [.collapseSidebar, .focusEditor])
    }
    return .result(dialog: .verbatim(dialog))
}

private enum ConversationSearchHelper {
    private static let maximumResultLimit = 50

    static func countDialog(_ count: Int) -> IntentDialog {
        .verbatim(String(format: String(localized: "%d conversation(s) matched your criteria."), count))
    }

    static func matchingConversations(keyword: String?, maxResults: Int) -> [Conversation] {
        guard AppEnvironment.isBootstrapped else { return [] }
        let limit = min(max(maxResults, 1), maximumResultLimit)
        let keyword = keyword?.nilIfEmpty
        let conversations = ConversationManager.shared.snapshotActiveConversations(renderEmojiIcon: false)
        let prefilter = makeIndexPrefilter(keyword: keyword)

        var matched: [Conversation] = []
        for conversation in conversations {
            if let keyword {
                if !conversation.title.localizedCaseInsensitiveContains(keyword) {
                    guard prefilter.shouldInspectMessages(for: conversation.id),
                          chatMessages(in: conversation).contains(where: { $0.matches(keyword: keyword) })
                    else { continue }
                }
            }
            matched.append(conversation)
            if matched.count >= limit { break }
        }
        return matched
    }

    static func searchSummaries(keyword: String?, maxResults: Int) -> [String] {
        guard AppEnvironment.isBootstrapped else { return [] }
        let limit = min(max(maxResults, 1), maximumResultLimit)
        let keyword = keyword?.nilIfEmpty
        let conversations = ConversationManager.shared.snapshotActiveConversations(renderEmojiIcon: false)
        let prefilter = makeIndexPrefilter(keyword: keyword)

        let headerFormatter = DateFormatter()
        headerFormatter.dateStyle = .medium
        headerFormatter.timeStyle = .short
        let messageFormatter = DateFormatter()
        messageFormatter.dateStyle = .short
        messageFormatter.timeStyle = .short

        var results: [String] = []
        for conversation in conversations {
            let titleMatched = keyword.map { conversation.title.localizedCaseInsensitiveContains($0) } ?? false
            if !titleMatched, !prefilter.shouldInspectMessages(for: conversation.id) {
                continue
            }
            let messages = chatMessages(in: conversation)
            let filteredMessages: [Message]
            if let keyword {
                let matched = messages.filter { $0.matches(keyword: keyword) }
                if !matched.isEmpty {
                    filteredMessages = matched
                } else if titleMatched {
                    filteredMessages = messages
                } else {
                    continue
                }
            } else {
                guard !messages.isEmpty else { continue }
                filteredMessages = messages
            }

            let title = conversation.title.nilIfEmpty ?? String(localized: "Conversation")
            let header = "\(title)\n\(headerFormatter.string(from: conversation.creation))"
            let body = filteredMessages.prefix(10).map { message -> String in
                let role: String = switch message.role {
                case .user: String(localized: "User")
                case .assistant: String(localized: "Assistant")
                default: message.role.rawValue.capitalized
                }
                let content = message.document.nilIfEmpty ?? message.reasoningContent.nilIfEmpty ?? String(localized: "(No Content)")
                return "\(String(format: "[%@] %@", messageFormatter.string(from: message.creation), role))\n\(content)"
            }
            results.append(([header] + body).joined(separator: "\n\n"))
            if results.count >= limit { break }
        }
        return results
    }

    private struct IndexPrefilter {
        let keyword: String?
        let candidateIds: Set<String>?
        let indexedFileIds: Set<String>
        let openFileIds: Set<String>

        func shouldInspectMessages(for conversationId: Conversation.ID) -> Bool {
            let files = ConversationManager.shared.files
            switch files.known(conversationId) {
            case .deleted:
                return false
            case .described:
                let entry = files.entry(for: conversationId)
                guard entry?.isDownloaded != false else { return false }
                let lower = conversationId.lowercased()
                guard indexedFileIds.contains(lower), !openFileIds.contains(lower) else { return true }
                if keyword != nil {
                    return candidateIds?.contains(lower) ?? true
                }
                return (entry?.chatMessageCount ?? 0) > 0
            case .unknown:
                return true
            }
        }
    }

    private static func makeIndexPrefilter(keyword: String?) -> IndexPrefilter {
        let files = ConversationManager.shared.files
        let candidateIds: Set<String>? = if let keyword, let index = files.activeIndex {
            try? index.searchConversationIds(matchingAllTerms: [keyword])
        } else {
            nil
        }
        return IndexPrefilter(
            keyword: keyword,
            candidateIds: candidateIds,
            indexedFileIds: files.indexedConversationIds(),
            openFileIds: ConversationSessionManager.shared.cachedConversationFileIDsSnapshot(),
        )
    }

    private static func chatMessages(in conversation: Conversation) -> [Message] { ConversationArchive.chatMessages(in: conversation.id) }
}
