//
//  InferenceIntentHandler.swift
//  FlowDown
//
//  Created by qaq on 4/11/2025.
//

import AppIntents
import ChatClientKit
import Foundation
import Storage
import UIKit
import UniformTypeIdentifiers

enum InferenceIntentHandler {
    /// Controls how system instructions are built for a Shortcut inference call.
    ///
    /// Utility/tool shortcuts (translate, summarize, rewrite, classify, extract,
    /// transcribe) use `.isolated` so the user's conversational persona prompts
    /// never pollute deterministic tool output or cause slow overthinking inside
    /// Shortcuts' ~30-second system timeout.
    enum SystemPromptMode: Equatable {
        /// Uses the app's default chat prompt (`defaultPrompt + additionalPrompt`).
        case applicationDefault
        /// Uses only the provided system prompt and ignores user chat prompts.
        case isolated(String)
        /// Uses a chat template prompt, optionally inheriting the app default prompt.
        case template(prompt: String, inheritApplicationPrompt: Bool)
    }

    enum QuickReplyTitleSource: Equatable {
        /// Derives the title from the user's trimmed input message.
        case userMessage
        /// Uses an explicit custom title hint (or falls back to the time-based
        /// title when `nil` / blank), avoiding system-authored prompt text.
        case custom(String?)
    }

    struct Options {
        let allowsImages: Bool
        let allowsAudio: Bool
        let allowsAttachments: Bool
        let enableWebReader: Bool
        let saveToConversation: Bool
        /// When set, the model must answer through this single tool; the
        /// returned value is the raw JSON arguments of that call. Requires a
        /// model with tool call capability.
        let forcedTool: ChatRequestBody.Tool?
        let titleSource: QuickReplyTitleSource
        let systemPromptMode: SystemPromptMode

        init(
            allowsImages: Bool,
            allowsAudio: Bool = false,
            allowsAttachments: Bool = false,
            enableWebReader: Bool = false,
            saveToConversation: Bool = false,
            forcedTool: ChatRequestBody.Tool? = nil,
            titleSource: QuickReplyTitleSource = .userMessage,
            systemPromptMode: SystemPromptMode = .applicationDefault,
        ) {
            self.allowsImages = allowsImages
            self.allowsAudio = allowsAudio
            self.allowsAttachments = allowsAttachments
            self.enableWebReader = enableWebReader
            self.saveToConversation = saveToConversation
            self.forcedTool = forcedTool
            self.titleSource = titleSource
            self.systemPromptMode = systemPromptMode
        }
    }

    struct ExecutionResult {
        let response: String
        let persistedDocument: String
        let reasoning: String
        let attachments: [RichEditorView.Object.Attachment]
        let modelIdentifier: ModelManager.ModelIdentifier
    }

    struct Dependencies {
        var resolveModelIdentifier: @MainActor (ShortcutsEntities.ModelEntity?) throws -> ModelManager.ModelIdentifier = {
            try InferenceIntentHandler.resolveModelIdentifier(model: $0)
        }

        var modelCapabilities: @MainActor (ModelManager.ModelIdentifier) -> Set<ModelCapabilities> = {
            ModelManager.shared.modelCapabilities(identifier: $0)
        }

        var preparePrompt: @MainActor () -> String = {
            InferenceIntentHandler.preparePrompt()
        }

        var streamingInfer: (
            ModelManager.ModelIdentifier,
            [ChatRequestBody.Message],
            [ChatRequestBody.Tool]?,
            ChatRequestBody.ToolChoice?
        ) async throws -> AsyncThrowingStream<ChatResponseChunk, Error> = { modelID, input, tools, toolChoice in
            // Shortcuts have a ~30-second execution limit and do not render tokens
            // incrementally, so bypass UI Markdown throttling (`throttleForUI: false`)
            // and fail fast on dropped connections (`failsOnCollectedErrors: true`).
            try await ModelManager.shared.streamingInfer(
                with: modelID,
                input: input,
                tools: tools,
                toolChoice: toolChoice,
                failsOnCollectedErrors: true,
                throttleForUI: false,
            )
        }

        var persistConversation: @MainActor (
            ModelManager.ModelIdentifier,
            String,
            [RichEditorView.Object.Attachment],
            String,
            String,
            Date,
            String?,
        ) -> Void = { modelIdentifier, userMessage, attachments, response, reasoning, date, titleSource in
            _ = InferenceIntentHandler.persistQuickReplyConversation(
                modelIdentifier: modelIdentifier,
                userMessage: userMessage,
                attachments: attachments,
                response: response,
                reasoning: reasoning,
                date: date,
                titleSource: titleSource,
            )
        }

        var webReaderToolSet: () -> ModelToolSet = {
            ModelToolSet(tools: [MTWebScraperTool()])
        }

        var mapError: (ModelManager.ModelIdentifier, any Error) -> Error = { modelID, error in
            if modelID == PrivateCloudComputeCenter.modelIdentifier,
               let failureText = PrivateCloudComputeCenter.shared.failureText(from: error)
            {
                return ShortcutError.inferenceFailed(failureText)
            }
            return error
        }

        var clock: () -> Date = { Date() }

        static var live: Self {
            .init()
        }
    }

    private struct PreparedImageResources {
        let contentPart: ChatRequestBody.Message.ContentPart
        let attachment: RichEditorView.Object.Attachment?
    }

    private struct PreparedAudioResources {
        let contentParts: [ChatRequestBody.Message.ContentPart]
        let attachment: RichEditorView.Object.Attachment?
    }

    /// Cap headless Web Reader tool rounds inside Shortcuts to stay comfortably
    /// within the ~30-second system timeout.
    static let maxHeadlessToolRounds = 4

    static var defaultDependencies: Dependencies = .live

    /// Resolves the system prompt mode for conversational asks with precedence:
    /// explicit custom system prompt > selected template > application default.
    @MainActor
    static func resolveConversationalPromptMode(
        customSystemPrompt: String?,
        templateEntity: ShortcutsEntities.ChatTemplateEntity?,
        templateLookup: ((ChatTemplate.ID) -> ChatTemplate?)? = nil,
    ) throws -> SystemPromptMode {
        if let trimmedCustom = customSystemPrompt?.trimmingCharacters(in: .whitespacesAndNewlines),
           !trimmedCustom.isEmpty
        {
            return .isolated(trimmedCustom)
        }

        if let templateEntity {
            let resolvedTemplate: ChatTemplate?
            if let templateLookup {
                resolvedTemplate = templateLookup(templateEntity.id)
            } else {
                try ShortcutEnvironmentGuard.ensureBootstrapped()
                resolvedTemplate = ChatTemplateManager.shared.template(for: templateEntity.id)
            }

            guard let resolvedTemplate else {
                throw ShortcutError.templateUnavailable
            }

            return .template(
                prompt: resolvedTemplate.prompt,
                inheritApplicationPrompt: resolvedTemplate.inheritApplicationPrompt,
            )
        }

        return .applicationDefault
    }

    static func execute(
        model: ShortcutsEntities.ModelEntity?,
        message: String,
        image: IntentFile?,
        audio: IntentFile?,
        options: Options,
        dependencies: Dependencies? = nil,
    ) async throws -> String {
        try await execute(
            model: model,
            message: message,
            images: image.map { [$0] } ?? [],
            audio: audio,
            attachments: [],
            options: options,
            dependencies: dependencies,
        )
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
        let result = try await executeDetailed(
            model: model,
            message: message,
            images: images,
            audio: audio,
            attachments: attachments,
            priorMessages: nil,
            includeAttachmentsInResult: options.saveToConversation,
            options: options,
            dependencies: dependencies,
        )
        return result.response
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
        let hasImages = !images.isEmpty
        let hasAudio = audio != nil
        let hasAttachments = !attachments.isEmpty

        if trimmedMessage.isEmpty,
           !(options.allowsImages && hasImages),
           !(options.allowsAudio && hasAudio),
           !(options.allowsAttachments && hasAttachments)
        {
            throw ShortcutError.emptyMessage
        }

        let modelIdentifier = try await MainActor.run {
            try dependencies.resolveModelIdentifier(model)
        }
        let modelCapabilities = await MainActor.run {
            dependencies.modelCapabilities(modelIdentifier)
        }
        if options.forcedTool != nil, !modelCapabilities.contains(.tool) {
            throw ShortcutError.toolCallNotSupportedByModel
        }

        var requestMessages: [ChatRequestBody.Message] = []
        if let priorMessages {
            requestMessages = priorMessages
        } else {
            let systemPrompts = await buildSystemPrompts(
                mode: options.systemPromptMode,
                prepareAppPrompt: dependencies.preparePrompt,
            )
            for prompt in systemPrompts {
                requestMessages.append(.system(content: .text(prompt)))
            }
        }

        let shouldBuildAttachments = options.saveToConversation || includeAttachmentsInResult
        var attachmentsForConversation: [RichEditorView.Object.Attachment] = []
        var contentParts: [ChatRequestBody.Message.ContentPart] = []

        if hasAttachments {
            guard options.allowsAttachments else { throw ShortcutError.invalidAttachment }
            for file in attachments {
                let textAttachment = try ShortcutFileReader.readTextAttachment(from: file)
                requestMessages.append(.user(
                    content: .text(["[\(textAttachment.name)]", textAttachment.textRepresentation].joined(separator: "\n")),
                ))
                if shouldBuildAttachments {
                    attachmentsForConversation.append(textAttachment)
                }
            }
        }

        if hasImages {
            guard options.allowsImages else { throw ShortcutError.imageNotAllowed }
            guard modelCapabilities.contains(.visual) else { throw ShortcutError.imageNotSupportedByModel }
            for image in images {
                let resources = try prepareImageResources(
                    from: image,
                    buildAttachment: shouldBuildAttachments,
                )
                contentParts.append(resources.contentPart)
                if let attachment = resources.attachment {
                    attachmentsForConversation.append(attachment)
                }
            }
        }

        if let audio {
            guard options.allowsAudio else { throw ShortcutError.audioNotAllowed }
            guard modelCapabilities.contains(.auditory) else { throw ShortcutError.audioNotSupportedByModel }
            let resources = try await prepareAudioResources(
                from: audio,
                buildAttachment: shouldBuildAttachments,
            )
            contentParts.append(contentsOf: resources.contentParts)
            if let attachment = resources.attachment {
                attachmentsForConversation.append(attachment)
            }
        }

        if !trimmedMessage.isEmpty {
            if contentParts.isEmpty {
                requestMessages.append(.user(content: .text(trimmedMessage)))
            } else {
                contentParts.append(.text(trimmedMessage))
                requestMessages.append(.user(content: .parts(contentParts)))
            }
        } else if !contentParts.isEmpty {
            requestMessages.append(.user(content: .parts(contentParts)))
        } else if !hasAttachments {
            throw ShortcutError.emptyMessage
        }

        let activeHeadlessToolSet: ModelToolSet?
        if options.forcedTool == nil,
           options.enableWebReader,
           modelCapabilities.contains(.tool)
        {
            let toolSet = dependencies.webReaderToolSet()
            activeHeadlessToolSet = toolSet.isEmpty ? nil : toolSet
            if activeHeadlessToolSet != nil {
                let leadingSystemCount = requestMessages.prefix { message in
                    if case .system = message { return true }
                    return false
                }.count
                requestMessages.insert(
                    .system(content: .text(ConversationSystemPromptBuilder.toolGuidance)),
                    at: leadingSystemCount,
                )
            }
        } else {
            activeHeadlessToolSet = nil
        }

        var toolDefinitions: [ChatRequestBody.Tool]?
        var toolChoice: ChatRequestBody.ToolChoice?
        if let forcedTool = options.forcedTool {
            toolDefinitions = [forcedTool]
            switch forcedTool {
            case let .function(name, _, _, _):
                toolChoice = .function(name: name)
            }
        } else if let activeHeadlessToolSet {
            toolDefinitions = activeHeadlessToolSet.definitions
        }

        var finalContent = ""
        var finalReasoning = ""
        var finalToolRequests: [ToolRequest] = []
        var toolRounds = 0

        while true {
            var roundContent = ""
            var roundReasoning = ""
            var roundToolRequests: [ToolRequest] = []

            do {
                let inference = try await dependencies.streamingInfer(
                    modelIdentifier,
                    requestMessages,
                    toolDefinitions,
                    toolChoice,
                )

                for try await chunk in inference {
                    switch chunk {
                    case let .text(value):
                        roundContent += value
                    case let .reasoning(value):
                        roundReasoning += value
                    case let .tool(call):
                        roundToolRequests.append(call)
                    case .image:
                        break
                    }
                }
            } catch {
                throw dependencies.mapError(modelIdentifier, error)
            }

            finalContent = roundContent
            finalReasoning = roundReasoning
            finalToolRequests = roundToolRequests

            guard let activeHeadlessToolSet,
                  !roundToolRequests.isEmpty,
                  toolRounds < Self.maxHeadlessToolRounds
            else {
                break
            }

            let trimmedRoundContent = roundContent.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedRoundReasoning = roundReasoning.trimmingCharacters(in: .whitespacesAndNewlines)
            let normalizedCalls = roundToolRequests.map {
                ToolCallArgumentRepair.normalize(request: $0, using: toolDefinitions)
            }

            requestMessages.append(.assistant(
                content: trimmedRoundContent.isEmpty ? nil : .text(roundContent),
                toolCalls: normalizedCalls.map {
                    .init(
                        id: $0.id,
                        function: .init(name: $0.name, arguments: $0.args),
                        extraFields: $0.extraFields,
                    )
                },
                reasoning: trimmedRoundReasoning.isEmpty ? nil : trimmedRoundReasoning,
            ))

            for request in normalizedCalls {
                let outputText = await executeHeadlessToolCall(request, toolSet: activeHeadlessToolSet)
                requestMessages.append(.tool(content: .text(outputText), toolCallID: request.id))
            }

            toolRounds += 1
        }

        if let forcedTool = options.forcedTool {
            guard case let .function(forcedName, _, _, _) = forcedTool,
                  let call = finalToolRequests.first(where: { $0.name == forcedName })
            else {
                throw ShortcutError.emptyResponse
            }
            return ExecutionResult(
                response: call.args,
                persistedDocument: call.args,
                reasoning: "",
                attachments: attachmentsForConversation,
                modelIdentifier: modelIdentifier,
            )
        }

        let trimmedContent = finalContent.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedReasoning = finalReasoning.trimmingCharacters(in: .whitespacesAndNewlines)
        var response = trimmedContent.isEmpty ? trimmedReasoning : trimmedContent
        var persistedDocument = trimmedContent

        if response.isEmpty {
            if finalToolRequests.isEmpty {
                throw ShortcutError.emptyResponse
            } else {
                response = String(localized: "Executed \(finalToolRequests.count) tool calls")
                persistedDocument = response
            }
        } else if trimmedContent.isEmpty, !trimmedReasoning.isEmpty {
            // Avoid duplicating reasoning text into both `document` and
            // `reasoningContent` when persisting reasoning-only turns.
            persistedDocument = String(localized: "Thinking finished without output any content.")
        }

        if options.saveToConversation {
            let now = dependencies.clock()
            let resolvedTitleSource: String? = switch options.titleSource {
            case .userMessage:
                trimmedMessage
            case let .custom(hint):
                hint
            }
            await dependencies.persistConversation(
                modelIdentifier,
                trimmedMessage,
                attachmentsForConversation,
                persistedDocument,
                trimmedReasoning,
                now,
                resolvedTitleSource,
            )
        }

        return ExecutionResult(
            response: response,
            persistedDocument: persistedDocument,
            reasoning: trimmedReasoning,
            attachments: attachmentsForConversation,
            modelIdentifier: modelIdentifier,
        )
    }

    private static func buildSystemPrompts(
        mode: SystemPromptMode,
        prepareAppPrompt: @escaping @MainActor () -> String,
    ) async -> [String] {
        switch mode {
        case .applicationDefault:
            let appPrompt = await MainActor.run {
                prepareAppPrompt().trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return appPrompt.isEmpty ? [] : [appPrompt]

        case let .isolated(prompt):
            let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? [] : [trimmed]

        case let .template(prompt, inheritApplicationPrompt):
            var result: [String] = []
            if inheritApplicationPrompt {
                let appPrompt = await MainActor.run {
                    prepareAppPrompt().trimmingCharacters(in: .whitespacesAndNewlines)
                }
                if !appPrompt.isEmpty {
                    result.append(appPrompt)
                }
            }
            let trimmedTemplatePrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedTemplatePrompt.isEmpty {
                result.append(trimmedTemplatePrompt)
            }
            return result
        }
    }

    private static func executeHeadlessToolCall(
        _ request: ToolRequest,
        toolSet: ModelToolSet,
    ) async -> String {
        guard let call = toolSet.resolve(request) else {
            return "No tool named \(request.name) is available. Call one of the provided tools instead."
        }
        guard call.tool.access == .general else {
            return "Tool \(request.name) requires interactive confirmation and cannot run in Shortcuts."
        }
        do {
            let output = try await call.tool.execute(call.arguments, context: .headless)
            return output.modelText
        } catch {
            return "Tool execution failed. Reason: \(error.localizedDescription)"
        }
    }

    @MainActor
    static func resolveModelIdentifier(model: ShortcutsEntities.ModelEntity?) throws -> ModelManager.ModelIdentifier {
        try ShortcutsModelCatalog.resolveModelIdentifier(explicit: model)
    }

    @MainActor
    static func preparePrompt() -> String {
        guard AppEnvironment.isBootstrapped else { return "" }
        let manager = ModelManager.shared
        var prompt = manager.defaultPrompt.createPrompt()
        let additional = manager.additionalPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !additional.isEmpty {
            if prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                prompt = additional
            } else {
                prompt += "\n" + additional
            }
        }
        return prompt
    }

    private static func prepareImageResources(
        from file: IntentFile,
        buildAttachment: Bool,
    ) throws -> PreparedImageResources {
        let data: Data
        do {
            data = try ShortcutFileReader.readData(from: file)
        } catch {
            throw ShortcutError.invalidImage
        }

        // Same normalization as the editor: capped size, upright pixels, no
        // metadata. ImageIO decodes straight to the target size, so a large
        // HEIC is never decoded at full resolution here.
        guard !data.isEmpty, let processed = ImageAttachmentProcessor.process(data: data) else {
            throw ShortcutError.invalidImage
        }

        guard let requestData = ImageAttachmentProcessor.jpegThumbnail(
            from: processed.data,
            maxPixelSize: 1024,
            quality: ImageAttachmentProcessor.jpegCompressionQuality,
        ) else {
            throw ShortcutError.invalidImage
        }
        let mimeType = "image/jpeg"

        let base64 = requestData.base64EncodedString()
        guard let url = URL(string: "data:\(mimeType);base64,\(base64)") else {
            throw ShortcutError.invalidImage
        }

        let attachment: RichEditorView.Object.Attachment?
        if buildAttachment {
            let previewData = ImageAttachmentProcessor.previewData(for: processed.data) ?? Data()
            let attachmentName = file.filename.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                ?? String(localized: "Image")

            attachment = RichEditorView.Object.Attachment(
                type: .image,
                name: attachmentName,
                previewImage: previewData,
                imageRepresentation: processed.data,
                textRepresentation: "",
                storageSuffix: UUID().uuidString,
            )
        } else {
            attachment = nil
        }

        return PreparedImageResources(contentPart: .imageURL(url), attachment: attachment)
    }

    private static func prepareAudioResources(
        from file: IntentFile,
        buildAttachment: Bool,
    ) async throws -> PreparedAudioResources {
        let data: Data
        do {
            data = try ShortcutFileReader.readData(from: file)
        } catch {
            throw ShortcutError.invalidAudio
        }

        guard !data.isEmpty else {
            throw ShortcutError.invalidAudio
        }

        let transcoded: AudioTranscoder.Result
        do {
            transcoded = try await AudioTranscoder.transcode(
                data: data,
                fileExtension: ShortcutFileReader.inferredFileExtension(from: file),
                output: .compressedQualityWAV,
            )
        } catch {
            throw ShortcutError.invalidAudio
        }

        let format = transcoded.format.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty?.lowercased() ?? "wav"
        let base64 = transcoded.data.base64EncodedString()

        let attachment: RichEditorView.Object.Attachment?
        var metadataLines: [String] = []
        if buildAttachment {
            let created = try await RichEditorView.Object.Attachment.makeAudioAttachment(
                transcoded: transcoded,
                storage: nil,
                suggestedName: file.filename.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
            )
            attachment = created
            metadataLines.append("[\(created.name)]")
            let details = created.textRepresentation.trimmingCharacters(in: .whitespacesAndNewlines)
            if !details.isEmpty {
                metadataLines.append(details)
            }
        } else {
            attachment = nil
            let suggestedName = file.filename.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                ?? String(localized: "Audio Clip")
            metadataLines.append("[\(suggestedName)]")
        }

        let contentParts: [ChatRequestBody.Message.ContentPart] = [
            .audioBase64(base64, format: format),
            .text(metadataLines.joined(separator: "\n")),
        ]

        return PreparedAudioResources(contentParts: contentParts, attachment: attachment)
    }

    static let quickReplyIconEmoji = "💨"

    static func quickReplyTitle(
        from titleSource: String?,
        date: Date,
        locale: Locale = .current,
    ) -> String {
        if let titleSource, let prefix = ConversationFallbackTitle.make(from: titleSource) {
            return prefix
        }

        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        let suffix = formatter.string(from: date)

        let titleFormat = String(
            localized: "Quick Reply %@",
        )
        return String(format: titleFormat, suffix)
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
    ) -> Conversation {
        let title = quickReplyTitle(from: titleSource, date: date)
        let iconData = quickReplyIconEmoji.textToImage(size: 128)?.pngData() ?? Data()

        let conversation = ConversationManager.shared.createNewConversation { conv in
            conv.update(\.icon, to: iconData)
            conv.update(\.title, to: title)
            conv.update(\.shouldAutoRename, to: false)
            if !modelIdentifier.isEmpty {
                conv.update(\.modelId, to: modelIdentifier)
            }
        }

        let session = ConversationSessionManager.shared.session(for: conversation.id)
        let userContent = userMessage.isEmpty
            ? String(localized: "Attachment shared via Shortcut.")
            : userMessage

        let userMessageObject = session.appendNewMessage(role: .user) {
            $0.update(\.document, to: userContent)
        }

        if !attachments.isEmpty {
            session.addAttachments(attachments, to: userMessageObject)
        }

        session.appendNewMessage(role: .assistant) {
            $0.update(\.document, to: response)
            if !reasoning.isEmpty {
                $0.update(\.reasoningContent, to: reasoning)
            }
        }

        session.save()
        session.notifyMessagesDidChange()
        return conversation
    }
}
