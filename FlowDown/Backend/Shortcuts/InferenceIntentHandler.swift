import AppIntents
import ChatClientKit
import Foundation
import Storage
import UIKit

enum InferenceIntentHandler {
    /// Utility shortcuts use `.isolated` so user chat personas never leak into
    /// deterministic output or cause slow reasoning inside Shortcuts' ~30s timeout.
    enum SystemPromptMode: Equatable {
        case applicationDefault
        case isolated(String)
        case template(prompt: String, inheritApplicationPrompt: Bool)
    }

    enum QuickReplyTitleSource: Equatable {
        case userMessage
        case custom(String?)
    }

    struct Options {
        let allowsImages: Bool
        var allowsAudio: Bool = false
        var allowsAttachments: Bool = false
        var enableWebReader: Bool = false
        var saveToConversation: Bool = false
        var forcedTool: ChatRequestBody.Tool? = nil
        var titleSource: QuickReplyTitleSource = .userMessage
        var systemPromptMode: SystemPromptMode = .applicationDefault
    }

    struct ExecutionResult {
        let response: String
        let persistedDocument: String
        let reasoning: String
        let attachments: [RichEditorView.Object.Attachment]
        let modelIdentifier: ModelManager.ModelIdentifier
    }

    struct Dependencies {
        var ensureModelsLoaded: () async throws -> Void = { try await ShortcutEnvironmentGuard.modelsLoaded() }
        var resolveModelIdentifier: @MainActor (ShortcutsEntities.ModelEntity?) throws -> ModelManager.ModelIdentifier = { try ShortcutsModelCatalog.resolveModelIdentifier(explicit: $0) }
        var modelCapabilities: @MainActor (ModelManager.ModelIdentifier) -> Set<ModelCapabilities> = { ModelManager.shared.modelCapabilities(identifier: $0) }
        var modelContextLength: @MainActor (ModelManager.ModelIdentifier) -> Int = { ModelManager.shared.modelContextLength(identifier: $0) }
        var preparePrompt: @MainActor () -> String = { InferenceIntentHandler.preparePrompt() }
        var streamingInfer: (ModelManager.ModelIdentifier, [ChatRequestBody.Message], [ChatRequestBody.Tool]?, ChatRequestBody.ToolChoice?) async throws -> AsyncThrowingStream<ChatResponseChunk, Error> = {
            // Bypass UI throttling and fail fast on dropped connections to fit Shortcuts' ~30s limit.
            try await ModelManager.shared.streamingInfer(with: $0, input: $1, tools: $2, toolChoice: $3, failsOnCollectedErrors: true, throttleForUI: false)
        }
        var persistConversation: @MainActor (ModelManager.ModelIdentifier, String, [RichEditorView.Object.Attachment], String, String, Date, String?) async -> Void = {
            _ = await InferenceIntentHandler.persistQuickReplyConversation(modelIdentifier: $0, userMessage: $1, attachments: $2, response: $3, reasoning: $4, date: $5, titleSource: $6)
        }
        var webReaderToolSet: () -> ModelToolSet = { ModelToolSet(tools: [MTWebScraperTool()]) }

        static var live: Self { .init() }
    }

    /// Cap headless Web Reader rounds to stay comfortably inside Shortcuts' ~30s timeout.
    static let maxHeadlessToolRounds = 4
    static let quickReplyIconEmoji = "💨"
    static var defaultDependencies: Dependencies = .live

    /// Precedence: custom system prompt > selected template > application default.
    @MainActor
    static func resolveConversationalPromptMode(
        customSystemPrompt: String?,
        templateEntity: ShortcutsEntities.ChatTemplateEntity?,
        templateLookup: ((ChatTemplate.ID) -> ChatTemplate?)? = nil,
    ) throws -> SystemPromptMode {
        if let custom = customSystemPrompt?.nilIfEmpty { return .isolated(custom) }
        guard let templateEntity else { return .applicationDefault }
        let resolvedTemplate: ChatTemplate?
        if let templateLookup {
            resolvedTemplate = templateLookup(templateEntity.id)
        } else {
            try ShortcutEnvironmentGuard.ensureBootstrapped()
            resolvedTemplate = ChatTemplateManager.shared.template(for: templateEntity.id)
        }
        guard let resolvedTemplate else { throw ShortcutError.templateUnavailable }
        return .template(prompt: resolvedTemplate.prompt, inheritApplicationPrompt: resolvedTemplate.inheritApplicationPrompt)
    }

    static func runTextTransform(
        model: ShortcutsEntities.ModelEntity?,
        text: String,
        directive: String,
    ) async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        guard let trimmed = text.nilIfEmpty else { throw ShortcutError.emptyMessage }
        let response = try await execute(model: model, message: trimmed, image: nil, audio: nil, options: .init(allowsImages: false, systemPromptMode: .isolated(directive)))
        return .result(value: response, dialog: .verbatim(response))
    }

    static func execute(
        model: ShortcutsEntities.ModelEntity?,
        message: String,
        image: IntentFile?,
        audio: IntentFile?,
        options: Options,
        dependencies: Dependencies? = nil,
    ) async throws -> String {
        try await execute(model: model, message: message, images: image.map { [$0] } ?? [], audio: audio, attachments: [], options: options, dependencies: dependencies)
    }

    static func execute(
        model: ShortcutsEntities.ModelEntity?,
        message: String,
        images: [IntentFile],
        audio: IntentFile?,
        attachments: [IntentFile] = [],
        options: Options,
        dependencies: Dependencies? = nil,
    ) async throws -> String {
        try await executeDetailed(
            model: model, message: message, images: images, audio: audio, attachments: attachments,
            priorMessages: nil, includeAttachmentsInResult: options.saveToConversation, options: options, dependencies: dependencies,
        ).response
    }

    static func executeDetailed(
        model: ShortcutsEntities.ModelEntity?,
        message: String,
        images: [IntentFile],
        audio: IntentFile?,
        attachments: [IntentFile] = [],
        priorMessages: [ChatRequestBody.Message]? = nil,
        includeAttachmentsInResult: Bool = false,
        options: Options,
        dependencies: Dependencies? = nil,
    ) async throws -> ExecutionResult {
        let dependencies = dependencies ?? defaultDependencies
        let trimmedMessage = message.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedMessage.isEmpty, !(options.allowsImages && !images.isEmpty), !(options.allowsAudio && audio != nil), !(options.allowsAttachments && !attachments.isEmpty) {
            throw ShortcutError.emptyMessage
        }
        // Wait for initial `.fdmodel` and `.fdmm` loading on cold background launch before resolving the model.
        try await dependencies.ensureModelsLoaded()
        // Before anything is sent: a first upgrade may turn out to wait for the person, and the answer could not be saved.
        if options.saveToConversation { try await ShortcutEnvironmentGuard.conversationsListed() }

        let (modelIdentifier, modelCapabilities) = try await MainActor.run { () throws -> (ModelManager.ModelIdentifier, Set<ModelCapabilities>) in
            let id = try dependencies.resolveModelIdentifier(model)
            return (id, dependencies.modelCapabilities(id))
        }
        if options.forcedTool != nil, !modelCapabilities.contains(.tool) { throw ShortcutError.toolCallNotSupportedByModel }

        var requestMessages: [ChatRequestBody.Message]
        if let priorMessages {
            requestMessages = priorMessages
        } else {
            let prompts = await buildSystemPrompts(mode: options.systemPromptMode, prepareAppPrompt: dependencies.preparePrompt)
            requestMessages = prompts.map { .system(content: .text($0)) }
        }
        let shouldBuildAttachments = options.saveToConversation || includeAttachmentsInResult
        var attachmentsForConversation: [RichEditorView.Object.Attachment] = []
        var handedOffAttachments = false
        defer {
            if !handedOffAttachments {
                for attachment in attachmentsForConversation {
                    LargeTextAttachmentStaging.remove(fileName: attachment.stagedFileName)
                }
            }
        }
        var contentParts: [ChatRequestBody.Message.ContentPart] = []

        if !attachments.isEmpty {
            guard options.allowsAttachments else { throw ShortcutError.invalidAttachment }
            for file in attachments {
                let textAttachment = try ShortcutFileReader.readTextAttachment(from: file, stageOriginal: shouldBuildAttachments)
                if let rendered = await ConversationAttachmentRenderer.message(
                    for: textAttachment,
                    supportsVision: modelCapabilities.contains(.visual),
                    supportsAudio: modelCapabilities.contains(.auditory),
                    hasScriptTool: false,
                ) {
                    requestMessages.append(rendered)
                }
                if shouldBuildAttachments { attachmentsForConversation.append(textAttachment) }
            }
        }
        if !images.isEmpty {
            guard options.allowsImages else { throw ShortcutError.imageNotAllowed }
            guard modelCapabilities.contains(.visual) else { throw ShortcutError.imageNotSupportedByModel }
            for image in images {
                let (part, attachment) = try prepareImage(from: image, buildAttachment: shouldBuildAttachments)
                contentParts.append(part)
                if let attachment { attachmentsForConversation.append(attachment) }
            }
        }
        if let audio {
            guard options.allowsAudio else { throw ShortcutError.audioNotAllowed }
            guard modelCapabilities.contains(.auditory) else { throw ShortcutError.audioNotSupportedByModel }
            let (parts, attachment) = try await prepareAudio(from: audio, buildAttachment: shouldBuildAttachments)
            contentParts.append(contentsOf: parts)
            if let attachment { attachmentsForConversation.append(attachment) }
        }

        if !trimmedMessage.isEmpty {
            requestMessages.append(.user(content: contentParts.isEmpty ? .text(trimmedMessage) : .parts(contentParts + [.text(trimmedMessage)])))
        } else if !contentParts.isEmpty {
            requestMessages.append(.user(content: .parts(contentParts)))
        } else if attachments.isEmpty {
            throw ShortcutError.emptyMessage
        }

        var activeHeadlessToolSet: ModelToolSet?
        var toolDefinitions: [ChatRequestBody.Tool]?

        if let forcedTool = options.forcedTool {
            // No tool_choice: thinking models reject a forced choice, so the prompt asks for the call instead.
            toolDefinitions = [forcedTool]
        } else if options.enableWebReader, modelCapabilities.contains(.tool) {
            let toolSet = dependencies.webReaderToolSet()
            if !toolSet.isEmpty {
                activeHeadlessToolSet = toolSet
                toolDefinitions = toolSet.definitions
                let systemEnd = requestMessages.prefix {
                    if case .system = $0 { return true }
                    return false
                }.count
                requestMessages.insert(.system(content: .text(ConversationSystemPromptBuilder.toolGuidance)), at: systemEnd)
            }
        }

        var content = ""
        var reasoning = ""
        var toolRequests: [ToolRequest] = []
        var toolRounds = 0

        while true {
            content = ""
            reasoning = ""
            toolRequests = []

            let contextLimit = await MainActor.run { dependencies.modelContextLength(modelIdentifier) }
            if KWWKContextPolicy.enforcesHardLimit(for: contextLimit) {
                let messagesSnapshot = requestMessages
                let toolsSnapshot = toolDefinitions ?? []
                let preservesReasoning = modelCapabilities.contains(.preservedThinking)
                let estimated = await Task.detached(priority: .userInitiated) {
                    ModelManager.shared.calculateEstimateTokensUsingCommonEncoder(
                        input: messagesSnapshot,
                        tools: toolsSnapshot,
                        includingReasoning: preservesReasoning,
                    )
                }.value
                if estimated > contextLimit {
                    throw KWWKContextPolicy.overflowError
                }
            }

            do {
                let stream = try await dependencies.streamingInfer(modelIdentifier, requestMessages, toolDefinitions, nil)
                for try await chunk in stream {
                    switch chunk {
                    case let .text(value): content += value
                    case let .reasoning(value): reasoning += value
                    case let .tool(call): toolRequests.append(call)
                    case .image: break
                    }
                }
            } catch {
                if modelIdentifier == PrivateCloudComputeCenter.modelIdentifier, let failureText = PrivateCloudComputeCenter.shared.failureText(from: error) {
                    throw ShortcutError.inferenceFailed(failureText)
                }
                throw error
            }

            guard let activeHeadlessToolSet, !toolRequests.isEmpty, toolRounds < Self.maxHeadlessToolRounds else { break }

            let normalizedCalls = toolRequests.map { ToolCallArgumentRepair.normalize(request: $0, using: toolDefinitions) }
            requestMessages.append(.assistant(
                content: content.nilIfEmpty != nil ? .text(content) : nil,
                toolCalls: normalizedCalls.map { .init(id: $0.id, function: .init(name: $0.name, arguments: $0.args), extraFields: $0.extraFields) },
                reasoning: reasoning.nilIfEmpty,
            ))
            for request in normalizedCalls {
                let output = await executeHeadlessToolCall(request, toolSet: activeHeadlessToolSet)
                requestMessages.append(.tool(content: .text(output), toolCallID: request.id))
            }
            toolRounds += 1
        }

        if let forcedTool = options.forcedTool {
            guard case let .function(forcedName, _, _, _) = forcedTool, let call = toolRequests.first(where: { $0.name == forcedName }) else {
                throw ShortcutError.emptyResponse
            }
            if includeAttachmentsInResult { handedOffAttachments = true }
            return ExecutionResult(response: call.args, persistedDocument: call.args, reasoning: "", attachments: attachmentsForConversation, modelIdentifier: modelIdentifier)
        }

        let trimmedContent = content.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedReasoning = reasoning.trimmingCharacters(in: .whitespacesAndNewlines)
        var response = trimmedContent.isEmpty ? trimmedReasoning : trimmedContent
        var persistedDocument = trimmedContent

        if response.isEmpty {
            guard !toolRequests.isEmpty else { throw ShortcutError.emptyResponse }
            response = String(localized: "Executed \(toolRequests.count) tool calls")
            persistedDocument = response
        } else if trimmedContent.isEmpty, !trimmedReasoning.isEmpty {
            // Avoid duplicating reasoning text into both `document` and `reasoningContent`.
            persistedDocument = String(localized: "Thinking finished without output any content.")
        }

        if options.saveToConversation {
            let resolvedTitleSource: String? = switch options.titleSource {
            case .userMessage: trimmedMessage
            case let .custom(hint): hint
            }
            handedOffAttachments = true
            await dependencies.persistConversation(modelIdentifier, trimmedMessage, attachmentsForConversation, persistedDocument, trimmedReasoning, Date(), resolvedTitleSource)
        } else if includeAttachmentsInResult {
            handedOffAttachments = true
        }

        return ExecutionResult(response: response, persistedDocument: persistedDocument, reasoning: trimmedReasoning, attachments: attachmentsForConversation, modelIdentifier: modelIdentifier)
    }

    @MainActor
    static func preparePrompt() -> String {
        guard AppEnvironment.isBootstrapped else { return "" }
        let manager = ModelManager.shared
        return [manager.defaultPrompt.createPrompt(), manager.additionalPrompt].compactMap(\.nilIfEmpty).joined(separator: "\n")
    }

    static func quickReplyTitle(from titleSource: String?, date: Date, locale: Locale = .current) -> String {
        if let titleSource, let prefix = ConversationFallbackTitle.make(from: titleSource) { return prefix }
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        return String(format: String(localized: "Quick Reply %@"), formatter.string(from: date))
    }

    @discardableResult
    @MainActor
    static func persistQuickReplyConversation(
        modelIdentifier: ModelManager.ModelIdentifier,
        userMessage: String,
        attachments: [RichEditorView.Object.Attachment],
        response: String,
        reasoning: String,
        date: Date,
        titleSource: String?,
    ) async -> Conversation {
        await ConversationManager.shared.conversationFilesListed()
        let title = quickReplyTitle(from: titleSource, date: date)
        let iconData = ConversationIcon.data(emoji: quickReplyIconEmoji)
        // The model that answers when none is chosen is no choice: the conversation follows the default model then.
        let defaultResolved = try? ShortcutsModelCatalog.resolveModelIdentifier(explicit: nil)
        let isChosenModel = !modelIdentifier.isEmpty && (defaultResolved.map { modelIdentifier.caseInsensitiveCompare($0) != .orderedSame } ?? true)
        let conversation = ConversationManager.shared.createNewConversation { conv in
            conv.update(\.icon, to: iconData)
            conv.update(\.title, to: title)
            conv.update(\.shouldAutoRename, to: false)
            if isChosenModel { conv.update(\.modelId, to: modelIdentifier) }
        }
        if isChosenModel { ConversationManager.shared.chooseModel(modelIdentifier, for: conversation.id) }
        let session = ConversationSessionManager.shared.session(for: conversation.id)
        appendShortcutExchange(to: session, userMessage: userMessage, attachments: attachments, response: response, reasoning: reasoning)
        await flushConversationFile(for: conversation.id)
        return conversation
    }

    /// Waits without blocking the main thread until a 6.0 conversation has finished opening and every queued write on
    /// its serial queue has hit disk, so background Shortcuts never lose writes on suspension (step 3, commit 3.6; Ato
    /// 5757 H4).
    static func flushConversationFile(for conversationID: Conversation.ID) async {
        if let session = await MainActor.run(body: { ConversationSessionManager.shared.cachedSession(for: conversationID) }) {
            await session.waitUntilOpen()
            await session.engine?.waitForPendingRowWrites()
        }
        _ = try? await DataAreaQueue.conversation(conversationID).perform {}
    }

    @MainActor
    static func appendShortcutExchange(
        to session: ConversationSession,
        userMessage: String,
        attachments: [RichEditorView.Object.Attachment],
        response: String,
        reasoning: String,
        applyFallbackTitle: Bool = false,
    ) {
        let userContent = userMessage.isEmpty ? String(localized: "Attachment shared via Shortcut.") : userMessage
        let userMessageObject = session.appendNewMessage(role: .user) { $0.update(\.document, to: userContent) }
        if !attachments.isEmpty { session.addAttachments(attachments, to: userMessageObject) }
        session.appendNewMessage(role: .assistant) {
            $0.update(\.document, to: response)
            if !reasoning.isEmpty { $0.update(\.reasoningContent, to: reasoning) }
        }
        if applyFallbackTitle { session.applyFallbackTitleIfNeeded() }
        session.save()
        session.notifyMessagesDidChange()
    }
}

private extension InferenceIntentHandler {
    static func buildSystemPrompts(mode: SystemPromptMode, prepareAppPrompt: @escaping @MainActor () -> String) async -> [String] {
        func fetchAppPrompt() async -> String? { await MainActor.run { prepareAppPrompt().nilIfEmpty } }
        switch mode {
        case .applicationDefault: return await fetchAppPrompt().map { [$0] } ?? []
        case let .isolated(prompt): return prompt.nilIfEmpty.map { [$0] } ?? []
        case let .template(prompt, inheritApp):
            return [inheritApp ? await fetchAppPrompt() : nil, prompt.nilIfEmpty].compactMap { $0 }
        }
    }

    static func executeHeadlessToolCall(_ request: ToolRequest, toolSet: ModelToolSet) async -> String {
        guard let call = toolSet.resolve(request) else { return "No tool named \(request.name) is available. Call one of the provided tools instead." }
        guard call.tool.access == .general else { return "Tool \(request.name) requires interactive confirmation and cannot run in Shortcuts." }
        do {
            return try await call.tool.execute(call.arguments, context: .headless).modelText
        } catch {
            return "Tool execution failed. Reason: \(error.localizedDescription)"
        }
    }

    static func prepareImage(from file: IntentFile, buildAttachment: Bool) throws -> (ChatRequestBody.Message.ContentPart, RichEditorView.Object.Attachment?) {
        let data = try ShortcutFileReader.readNonEmptyData(from: file, invalidError: .invalidImage)
        guard let processed = ImageAttachmentProcessor.process(data: data),
              let requestData = ImageAttachmentProcessor.jpegThumbnail(from: processed.data, maxPixelSize: 1024, quality: ImageAttachmentProcessor.jpegCompressionQuality),
              let url = URL(string: "data:image/jpeg;base64,\(requestData.base64EncodedString())")
        else { throw ShortcutError.invalidImage }
        let attachment: RichEditorView.Object.Attachment? = buildAttachment ? RichEditorView.Object.Attachment(
            type: .image,
            name: file.filename.nilIfEmpty ?? String(localized: "Image"),
            previewImage: ImageAttachmentProcessor.previewData(for: processed.data) ?? Data(),
            imageRepresentation: processed.data,
            textRepresentation: "",
            storageSuffix: UUID().uuidString,
        ) : nil
        return (.imageURL(url), attachment)
    }

    static func prepareAudio(from file: IntentFile, buildAttachment: Bool) async throws -> ([ChatRequestBody.Message.ContentPart], RichEditorView.Object.Attachment?) {
        let transcoded = try await ShortcutFileReader.transcodeAudio(from: file, output: .compressedQualityWAV)
        let format = transcoded.format.nilIfEmpty?.lowercased() ?? "wav"
        var metadataLines: [String] = []
        let attachment: RichEditorView.Object.Attachment?
        if buildAttachment {
            let created = try await RichEditorView.Object.Attachment.makeAudioAttachment(transcoded: transcoded, storage: nil, suggestedName: file.filename.nilIfEmpty)
            attachment = created
            metadataLines.append("[\(created.name)]")
            if let details = created.textRepresentation.nilIfEmpty { metadataLines.append(details) }
        } else {
            attachment = nil
            let name = file.filename.nilIfEmpty ?? String(localized: "Audio Clip")
            metadataLines.append("[\(name)]")
        }
        return ([.audioBase64(transcoded.data.base64EncodedString(), format: format), .text(metadataLines.joined(separator: "\n"))], attachment)
    }
}
