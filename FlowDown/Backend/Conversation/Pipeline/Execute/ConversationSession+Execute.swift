import ChatClientKit
import Foundation
import Storage
import UIKit
import UniformTypeIdentifiers

enum ToolCallState {
    static let running = 0
    static let succeeded = 1
    static let failed = 2
}

enum ReplyErrorDocument {
    static let prefix = "```error\n"
    static let legacyPrefix = "```\n"
    static func document(for description: String) -> String { prefix + description }

    static func description(in document: String, isStreaming: Bool = false) -> String? {
        let trimmed = document.trimmingCharacters(in: .whitespacesAndNewlines)
        let body: Substring
        if trimmed.hasPrefix(prefix) { body = trimmed.dropFirst(prefix.count) }
        else if !isStreaming, trimmed.hasPrefix(legacyPrefix) { body = trimmed.dropFirst(legacyPrefix.count) }
        else { return nil }
        return body.contains("```") ? nil : String(body).nilIfEmpty
    }
}

struct InferenceUserCancellationError: LocalizedError {
    var errorDescription: String? { String(localized: "User cancelled the operation.") }
}

extension ConversationSession {
    static let toolRoundLimit = 64

    func cancelCurrentTask(completion: @escaping () -> Void) {
        guard let task = currentTask else {
            Task { @MainActor in completion() }
            return
        }
        Logger.app.infoFile("cancel current task for conversation: \(id)")
        task.cancel()
        let readsOnMain = engine != nil
        Task.detached { [self] in
            while await hasCurrentTask(readingOnMain: readsOnMain) { try? await Task.sleep(for: .milliseconds(100)) }
            Logger.app.infoFile("current task cancelled for conversation: \(id)")
            await MainActor.run {
                ConversationSessionManager.shared.markSessionCompleted(self.id)
                completion()
            }
        }
    }

    /// Whether a task still runs. The 6.0 path (`FDConvSession`) sets `currentTask` on the main thread only, so it is read
    /// there too: read from this detached task, it raced with the send that ends (Thread Sanitizer, commit 8). Today's
    /// path sets it from its own task and reads it as it did.
    private func hasCurrentTask(readingOnMain: Bool) async -> Bool {
        guard readingOnMain else { return currentTask != nil }
        return await MainActor.run { currentTask != nil }
    }

    func checkCancellation() throws {
        guard let task = currentTask, !task.isCancelled else { throw InferenceUserCancellationError() }
    }

    func requestUpdate() async { notifyMessagesDidChange() }

    /// `resendsLastMessage` says this turn sends the last user message again (Retry); nil takes what Redo (Edit) noted.
    func doInfere(modelID: ModelManager.ModelIdentifier, inputObject: RichEditorView.Object, carriedPreviousVersions: [AssistantReplyVersion] = [], resendsLastMessage: Bool? = nil, completion: @escaping () -> Void) {
        assert(Thread.isMainThread)
        if let engine { return engine.send(modelID: modelID, object: inputObject, completion: completion) }
        if isReadOnlyMigrationFallback {
            Logger.app.infoFile("[Migration] refusing send on read-only failed conversation \(id)")
            completion()
            return
        }
        let resending = resendsLastMessage ?? resendsLastMessageOnNextSend
        resendsLastMessageOnNextSend = false
        cancelCurrentTask { [self] in
            Logger.app.infoFile("do infere called: \(id) chat=\(models.chat ?? "-") task=\(models.auxiliary ?? "-")")
            var backgroundTask: UIBackgroundTaskIdentifier = .invalid
            backgroundTask = UIApplication.shared.beginBackgroundTask { [weak self] in
                Logger.app.errorFile("background task expired for conversation: \(self?.id.description ?? "unknown")")
                self?.currentTask?.cancel()
                UIApplication.shared.endBackgroundTask(backgroundTask)
                backgroundTask = .invalid
            }
            currentTask = Task {
                await MainActor.run {
                    self.notePreExecutionMessages()
                    ConversationSessionManager.shared.markSessionExecuting(id)
                }
                defer {
                    if backgroundTask != .invalid {
                        let taskID = backgroundTask
                        backgroundTask = .invalid
                        Task { @MainActor in UIApplication.shared.endBackgroundTask(taskID) }
                    }
                }
                showActivity()
                await requestUpdate()
                await doInfereExecute(modelID: modelID, inputObject: inputObject, carriedPreviousVersions: carriedPreviousVersions, resending: resending)
                self.currentTask = nil
                await MainActor.run {
                    ConversationSessionManager.shared.markSessionCompleted(id)
                    ConversationSessionManager.shared.resolvePendingRefresh(for: id)
                    completion()
                }
            }
        }
    }

    /// On the main actor, like everything below that changes rows: the message list and the engine read them there.
    @MainActor
    private func doInfereExecute(modelID: ModelManager.ModelIdentifier, inputObject: RichEditorView.Object, carriedPreviousVersions: [AssistantReplyVersion] = [], resending: Bool) async {
        let modelCapabilities = ModelManager.shared.modelCapabilities(identifier: modelID)
        assert(models.chat != nil)
        save()

        var requestMessages: [ChatRequestBody.Message] = []
        await buildInitialRequestMessages(&requestMessages, modelCapabilities, contextPlacement: ConversationSystemPromptBuilder.contextPlacement(for: modelID))
        let historyCount = requestMessages.filter { !$0.isSystemMessage }.count

        var turnUserMessageID: Message.ID?
        do {
            try await doInfereExecuteCore(inputObject, modelCapabilities, &requestMessages, modelID, historyCount: historyCount, resending: resending, turnUserMessageID: &turnUserMessageID)
        } catch {
            logger.errorFile("send failed in conversation \(id): \(error.logCode)")
            finalizeInterruptedReasoning()
            let cloudFailureText = modelID == PrivateCloudComputeCenter.modelIdentifier ? PrivateCloudComputeCenter.shared.failureText(from: error) : nil
            let sanitized = cloudFailureText ?? error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
            if cloudFailureText != nil || error is InferenceUserCancellationError {
                appendNewMessage(role: .hint) { $0.update(\.document, to: sanitized) }
            } else {
                appendNewMessage(role: .assistant) { $0.update(\.document, to: ReplyErrorDocument.document(for: sanitized)) }
            }
        }

        if let turnUserMessageID, !carriedPreviousVersions.isEmpty { attachCarriedPreviousVersions(carriedPreviousVersions, afterUserMessageID: turnUserMessageID) }
        stopThinkingForAll()
        await requestUpdate()
        save()
        endActivity()
    }

    func finalizeInterruptedReasoning() {
        for message in messages where message.role == .assistant && message.reasoningContent.nilIfEmpty != nil && message.document.nilIfEmpty == nil {
            message.update(\.document, to: String(localized: "Thinking finished without output any content."))
        }
    }

    func requestLinkContentIndex(_ url: URL) -> Int {
        assert(!Thread.isMainThread)
        let index = linkedContents.count + 1
        linkedContents[index] = url
        Logger.app.infoFile("request link content index: \(index)")
        return index
    }

    private func appendHint(_ text: String) async {
        appendNewMessage(role: .hint) { $0.update(\.document, to: text) }
        await requestUpdate()
    }

    @MainActor
    private func doInfereExecuteCore(
        _ object: RichEditorView.Object, _ modelCapabilities: Set<ModelCapabilities>,
        _ requestMessages: inout [ChatRequestBody.Message], _ modelID: ModelManager.ModelIdentifier,
        historyCount: Int, resending: Bool, turnUserMessageID: inout Message.ID?,
    ) async throws {
        let modelName = ModelManager.shared.modelName(identifier: modelID)
        let modelWillExecuteTools = if case let .bool(value) = object.options[.tools] { value } else { false }
        if modelWillExecuteTools { assert(modelCapabilities.contains(.tool)) }

        try checkCancellation()
        showActivity()
        let sentTimestamp = Date().promptDateTime()
        let userMessage = appendNewMessage(role: .user)
        turnUserMessageID = userMessage.objectId
        userMessage.update(\.document, to: object.text)
        recordPromptTimestamp(sentTimestamp, on: userMessage)

        let attachments = await Task.detached(priority: .userInitiated) { object.attachments.map(Self.withSendableImage) }.value
        addAttachments(attachments, to: userMessage)
        await requestUpdate()
        updateAttachments(attachments, for: userMessage)
        save()
        applyFallbackTitleIfNeeded()

        try checkCancellation()
        await noteImagesRequiringVisualInput(attachments, modelCapabilities: modelCapabilities)
        if !attachments.isEmpty {
            showActivity(String(localized: "Processing Attachments"))
            requestMessages.append(contentsOf: await makeMessageFromAttachments(attachments, modelCapabilities: modelCapabilities))
            save()
        }
        try await prepareMCPServersBeforeRun()

        let toolSet: ModelToolSet = modelWillExecuteTools ? await ModelToolsManager.shared.makeToolSet() : .empty
        await ConversationSystemPromptBuilder.appendMessages(
            to: &requestMessages,
            input: .init(userText: object.text, modelName: modelName, modelWillExecuteTools: modelWillExecuteTools, userMessageTimestamp: sentTimestamp, contextPlacement: ConversationSystemPromptBuilder.contextPlacement(for: modelID)),
            dependencies: .live(),
        )
        try checkCancellation()
        save()

        var shouldContinue = false
        var toolRounds = 0
        repeat {
            shouldContinue = try await doMainInferenceOnce(modelID, &requestMessages, toolSet, modelWillExecuteTools, shouldContinue, historyCount: historyCount, resending: resending)
            save()
            if shouldContinue {
                toolRounds += 1
                if toolRounds >= Self.toolRoundLimit {
                    await appendHint(Self.roundLimitHint(toolRounds))
                    shouldContinue = false
                }
            }
        } while shouldContinue

        await requestUpdate()
        Logger.app.infoFile("inference done")
        try checkCancellation()
        if shouldAutoRename { await updateTitleAndIcon() }
    }

    /// The hint shown when a turn stops at `toolRoundLimit` rounds of tool calls.
    static func roundLimitHint(_ rounds: Int) -> String { String(localized: "Stopped after \(rounds) rounds of tool calls.") }

    /// Connects the enabled MCP servers before a run and notes the sign-in problems they report, as a turn does before its
    /// first request. `checkingCancellation` replaces `checkCancellation()` (which needs `currentTask`) for a caller that
    /// tracks cancellation itself.
    func prepareMCPServersBeforeRun(checkingCancellation: (() throws -> Void)? = nil) async throws {
        guard MCPService.shared.hasEnabledServers else { return }
        showActivity(String(localized: "Preparing Model Context"))
        let mcpErrors = await MCPService.shared.prepareForConversation { [weak self] in self?.showActivity($0) }
        if let checkingCancellation { try checkingCancellation() } else { try checkCancellation() }
        await noteMCPAuthorizationProblems(mcpErrors)
        showActivity(String(localized: "Preparing Model Context"))
    }

    func noteMCPAuthorizationProblems(_ errors: [Swift.Error]) async {
        var appended = false
        for case let mcpError as MCPError in errors {
            switch mcpError {
            case .signInRequired, .clientIDRequired, .authorizationUnsupported, .missingSecret:
                if mcpAuthorizationHintsShown.insert(mcpError.localizedDescription).inserted {
                    appendNewMessage(role: .hint) { $0.update(\.document, to: mcpError.localizedDescription) }
                    appended = true
                }
            default: break
            }
        }
        if appended { await requestUpdate() }
    }

    @MainActor
    private func append(_ value: String, of message: Message, to keyPath: KeyPath<Message, String>) async {
        let current = message[keyPath: keyPath]
        let updated = current + value
        message.update(keyPath, to: updated)
        let delta = updated.count - current.count
        guard delta > 0 else { return }
        recordVisibleProgress()
        await MainActor.run { ConversationSessionManager.shared.countIncomingTokens(delta) }
    }

    /// `requestMessages` is the whole conversation; what is sent is that list with the conversation's context cut applied.
    /// `historyCount` is how many of its non-system messages came from earlier turns. `resending` marks a turn that sends
    /// the last user message again; it only matters for the turn's first request.
    @MainActor
    func doMainInferenceOnce(_ modelID: ModelManager.ModelIdentifier, _ requestMessages: inout [ChatRequestBody.Message], _ toolSet: ModelToolSet, _ modelWillExecuteTools: Bool, _ isImmediateFollowUpAfterToolCall: Bool, historyCount: Int = 0, resending: Bool = false) async throws -> Bool {
        await requestUpdate()
        showActivity()
        let tools = toolSet.definitions
        let sending = try await prepareRequestForSending(requestMessages, modelID: modelID, tools: tools, historyCount: historyCount, followsToolCalls: isImmediateFollowUpAfterToolCall, resendingTurn: resending && !isImmediateFollowUpAfterToolCall)
        let message = appendNewMessage(role: .assistant)
        encodeAdditionalInfoAndAttachToMessage(message, dic: ["model_id": modelID])
        let stream = try await ModelManager.shared.streamingInfer(with: modelID, input: sending, tools: tools)
        defer { self.stopThinking(for: message.objectId) }

        var pendingToolCalls: [ToolRequest] = []
        var generatedImages: [ImageContent] = []
        for try await resp in stream {
            switch resp {
            case let .reasoning(value): await append(value, of: message, to: \.reasoningContent)
            case let .text(value): await append(value, of: message, to: \.document)
            case let .tool(call):
                showActivity()
                pendingToolCalls.append(call)
            case let .image(imageContent):
                guard UIImage(data: imageContent.data) != nil else {
                    Logger.model.warning("skip invalid generated image payload (size: \(imageContent.data.count) bytes)")
                    break
                }
                recordVisibleProgress()
                generatedImages.append(imageContent)
                let sequence = generatedImages.count
                let name = sequence > 1 ? String(localized: "Generated Image #\(sequence)") : String(localized: "Generated Image")
                let holder = appendNewMessage(role: .user)
                holder.update(\.document, to: String(localized: "Received an image"))
                markAsAttachmentHolder(holder)
                let stored = await Task.detached(priority: .userInitiated) { ImageAttachmentProcessor.sendablePayload(for: imageContent.data)?.data ?? imageContent.data }.value
                addAttachments([.init(type: .image, name: name, previewImage: stored, imageRepresentation: stored, textRepresentation: "", storageSuffix: UUID().uuidString)], to: holder)
                PublicFolder.saveGeneratedImage(stored)
                await requestUpdate()
            }
            if !message.document.isEmpty { stopThinking(for: message.objectId) } else if !message.reasoningContent.isEmpty { startThinking(for: message.objectId) }
            await requestUpdate()
        }
        stopThinking(for: message.objectId)
        await requestUpdate()

        if !message.document.isEmpty {
            logger.infoFile("reply \(message.objectId) received: \(message.document.count) characters")
            message.update(\.document, to: Self.resolveReferences(in: message.document, with: linkedContents.mapValues(\.absoluteString)))
        }
        if message.document.isEmpty, !generatedImages.isEmpty {
            message.update(\.document, to: generatedImages.count > 1 ? String(localized: "Received \(generatedImages.count) images.") : String(localized: "Received an image"))
        }

        let trimmedReasoning = message.reasoningContent.nilIfEmpty
        let trimmedDocument = message.document.nilIfEmpty
        let producedNothing = trimmedReasoning == nil && trimmedDocument == nil && generatedImages.isEmpty && pendingToolCalls.isEmpty
        if producedNothing, Task.isCancelled { throw InferenceUserCancellationError() }
        if isImmediateFollowUpAfterToolCall, producedNothing {
            discard(messageIdentifier: message.objectId)
            await requestUpdate()
            return false
        }
        if trimmedReasoning != nil, trimmedDocument == nil {
            message.update(\.document, to: String(localized: "Thinking finished without output any content."))
            if !pendingToolCalls.isEmpty { markDocumentAsPlaceholder(message) }
        }

        pendingToolCalls = pendingToolCalls.map { ToolCallArgumentRepair.normalize(request: $0, using: tools) }
        let toolCallGroup = modelWillExecuteTools && !pendingToolCalls.isEmpty ? UUID().uuidString : nil
        if let toolCallGroup { markToolCallGroup(toolCallGroup, on: message) }
        await requestUpdate()
        requestMessages.append(.assistant(
            content: trimmedDocument == nil ? nil : .text(message.document),
            toolCalls: pendingToolCalls.map { .init(id: $0.id, function: .init(name: $0.name, arguments: $0.args), extraFields: $0.extraFields) },
            reasoning: trimmedReasoning,
        ))
        if producedNothing { throw NSError.localized(String(localized: "No response from model."), domain: "Inference Service") }
        guard modelWillExecuteTools else {
            assert(pendingToolCalls.isEmpty)
            return false
        }
        guard let toolCallGroup else { return false }
        try await performToolCalls(pendingToolCalls, group: toolCallGroup, toolSet: toolSet, modelID: modelID, requestMessages: &requestMessages)
        return true
    }

    /// Rows of one response share `group`, so replay rebuilds the same assistant message, results, and image placement.
    @MainActor
    func performToolCalls(_ requests: [ToolRequest], group: String, toolSet: ModelToolSet, modelID: ModelManager.ModelIdentifier, requestMessages: inout [ChatRequestBody.Message]) async throws {
        showActivity(String(localized: "Utilizing tool call"))
        var deferredAttachments: [ChatRequestBody.Message] = []
        for (index, request) in requests.enumerated() {
            try checkCancellation()
            let (result, attachmentMessages) = try await performToolCall(request, group: group, index: index, toolSet: toolSet, modelID: modelID)
            requestMessages.append(.tool(content: .text(result), toolCallID: request.id))
            deferredAttachments.append(contentsOf: attachmentMessages)
        }
        requestMessages.append(contentsOf: deferredAttachments)
        await requestUpdate()
    }

    @MainActor
    private func performToolCall(_ request: ToolRequest, group: String, index: Int, toolSet: ModelToolSet, modelID: ModelManager.ModelIdentifier) async throws -> (String, [ChatRequestBody.Message]) {
        guard let call = toolSet.resolve(request) else {
            Logger.chatService.errorFile("unable to find tool for request: \(request.name)")
            let row = appendNewMessage(role: .toolHint)
            recordToolCall(request, group: group, index: index, on: row)
            row.update(\.toolStatus, to: .init(name: request.name, state: ToolCallState.failed, message: Self.unknownToolMessage(request.name)))
            let sent = Self.unknownToolModelText(request.name)
            recordModelOutput(sent, on: row)
            await requestUpdate()
            return (sent, [])
        }
        let tool = call.tool
        showActivity(String(localized: "Utilizing tool: \(tool.interfaceName)"))
        let row = appendNewMessage(role: tool.transcriptRole)
        recordToolCall(request, group: group, index: index, on: row)
        if row.role == .toolHint { row.update(\.toolStatus, to: .init(name: tool.interfaceName, state: ToolCallState.running, message: "")) }
        await requestUpdate()
        hideActivity()

        do {
            if ModelToolAuthorization.needsApproval(tool) {
                let approval = await Self.approvalRequest(for: call)
                let decision = await toolApprovalGate.request(approval)
                try checkCancellation()
                guard decision == .approve else { throw ModelToolDenial() }
            }
            let output = try await tool.execute(call.arguments, context: .init(session: self, row: row))
            var attachmentCount: Int?
            var attachmentMessages: [ChatRequestBody.Message] = []
            if !output.images.isEmpty || !output.audio.isEmpty || !output.files.isEmpty {
                let attachments = await collectAttachments(of: output, from: tool, group: group).filter { $0.type != .text }
                if !output.images.isEmpty || !output.audio.isEmpty { attachmentCount = attachments.count }
                attachmentMessages = await makeMessageFromAttachments(attachments, modelCapabilities: ModelManager.shared.modelCapabilities(identifier: modelID))
            }
            let texts = Self.succeededToolCallTexts(output, attachmentCount: attachmentCount, interfaceName: tool.interfaceName, calledName: request.name)
            settleToolRow(row, state: ToolCallState.succeeded, message: texts.shown, modelText: texts.modelText)
            await requestUpdate()
            return (texts.modelText, attachmentMessages)
        } catch is ModelToolDenial {
            let sent = Self.deniedToolCallModelText
            settleToolRow(row, state: ToolCallState.failed, message: Self.deniedToolCallMessage, modelText: sent)
            await requestUpdate()
            return (sent, [])
        } catch {
            let kept = error as? ModelToolFilesKept
            if let kept { _ = await collectAttachments(of: .init(text: "", files: kept.files), from: tool, group: group) }
            let reason = kept?.reason ?? error
            let cancelled = reason is CancellationError || reason is InferenceUserCancellationError || Task.isCancelled
            let sent = cancelled ? Self.cancelledToolCallText(kept: kept) : Self.failedToolCallModelText(error)
            settleToolRow(row, state: ToolCallState.failed, message: cancelled ? Self.cancelledToolCallMessage : error.localizedDescription, modelText: sent)
            save()
            await requestUpdate()
            if cancelled { throw InferenceUserCancellationError() }
            return (sent, [])
        }
    }

    /// What later turns replay for a call the user cancelled; fixed English so the app language never changes it.
    static let cancelledToolCallModelText = "Cancelled by user."
    /// The same for a call stopped after it had written files for the user (`kept`), which stay in the conversation.
    static func cancelledToolCallText(kept: ModelToolFilesKept?) -> String {
        [cancelledToolCallModelText, kept?.note].compactMap(\.self).joined(separator: "\n")
    }
    /// What the row of a cancelled call shows.
    static var cancelledToolCallMessage: String { String(localized: "Cancelled by user.") }
    /// What the model reads for a call the user denied.
    static let deniedToolCallModelText = "The user denied this call. Do not retry it unless the user asks you to."
    /// What the row of a denied call shows.
    static var deniedToolCallMessage: String { String(localized: "Tool call denied.") }
    /// What the model reads for a call to a name no offered tool has.
    static func unknownToolModelText(_ name: String) -> String { "No tool named \(name) is available. Call one of the provided tools instead." }
    /// What the row of a call to a name no offered tool has shows.
    static func unknownToolMessage(_ name: String) -> String { String(localized: "Unable to process tool request with name: \(name)") }
    /// What the model reads for a call whose tool threw.
    static func failedToolCallModelText(_ error: Swift.Error) -> String { "Tool execution failed. Reason: \(error.localizedDescription)" }

    /// The card the user approves a call on: the tool's name, icon and MCP server, the model's reason, and the arguments.
    static func approvalRequest(for call: ModelToolSet.Call) async -> ModelToolApprovalRequest {
        let tool = call.tool
        return await ModelToolApprovalRequest(
            id: UUID(), toolName: tool.interfaceName, icon: tool.interfaceIcon,
            source: (tool as? MCPTool).flatMap { MCPService.shared.server(with: $0.toolInfo.serverID)?.displayName },
            reason: call.reason, summary: tool.approvalSummary(for: call.arguments),
            arguments: call.arguments.json, argumentOrder: call.argumentOrder,
            code: tool.approvalCode(for: call.arguments),
        )
    }

    /// A successful call's texts: what its row shows (`truncatedText`) and what the model reads (`modelText`).
    /// `attachmentCount` is the number of files kept from what it returned, nil when it returned none: then both texts
    /// get a line about them, the row's in the app language with the tool's display name, the model's in fixed English
    /// with the name it called.
    static func succeededToolCallTexts(_ output: ModelToolOutput, attachmentCount: Int?, interfaceName: String, calledName: String) -> (shown: String, modelText: String) {
        guard let attachmentCount else { return (output.truncatedText, output.modelText) }
        let shown = [output.text, collectedAttachmentsSummary(attachmentCount, tool: interfaceName)].filter { $0.nilIfEmpty != nil }.joined(separator: "\n")
        let sent = [output.text, collectedAttachmentsModelText(attachmentCount, tool: calledName)].filter { $0.nilIfEmpty != nil }.joined(separator: "\n")
        return (ModelToolOutput(text: shown).truncatedText, ModelToolOutput(text: sent).modelText)
    }

    /// What the holder row of a call's files shows.
    static func collectedAttachmentsSummary(_ count: Int, tool interfaceName: String) -> String { String(localized: "Collected \(count) attachments from tool \(interfaceName).") }
    /// What later turns replay for a call that was still running when the app quit.
    static let interruptedToolCallModelText = "Tool call was interrupted."

    /// What the model reads about the files a call returned. The row shows the localized text with the tool's display name;
    /// the model gets fixed English with the name it called.
    static func collectedAttachmentsModelText(_ count: Int, tool name: String) -> String { "Collected \(count) attachments from tool \(name)." }

    /// `message` is what the row shows, and what later turns replay unless `modelText` differs from it: only then is
    /// `modelText` stored as well, so a successful call keeps its output once.
    @MainActor
    private func settleToolRow(_ row: Message, state: Int, message: String, modelText: String) {
        guard row.role == .toolHint else { return assertionFailure("unexpected tool row role \(row.role)") }
        var status = row.toolStatus
        status.state = state
        status.message = message
        row.update(\.toolStatus, to: status)
        if modelText != message { recordModelOutput(modelText, on: row) }
    }

    @MainActor
    private func collectAttachments(of output: ModelToolOutput, from tool: any ModelTool, group: String) async -> [RichEditorView.Object.Attachment] {
        let collectorMessage = appendNewMessage(role: .user)
        markAsAttachmentHolder(collectorMessage)
        markToolCallGroup(group, on: collectorMessage)
        let media = await Self.toolOutputAttachments(output, toolName: tool.interfaceName) { [self] in showActivity($0) }
        let objects = media + Self.fileAttachments(output.files)
        collectorMessage.update(\.document, to: Self.collectedAttachmentsSummary(objects.count, tool: tool.interfaceName))
        addAttachments(objects, to: collectorMessage)
        updateAttachments(objects, for: collectorMessage)
        await requestUpdate()
        return objects
    }

    /// The text files a call wrote for the user, as the conversation keeps them.
    static func fileAttachments(_ files: [ModelToolOutput.TextFile]) -> [RichEditorView.Object.Attachment] {
        files.map { .init(type: .text, name: $0.name, textRepresentation: $0.text, storageSuffix: "") }
    }

    /// The images and audio a call returned, as its holder row keeps them: images processed for storage, audio transcoded
    /// (a clip that fails is left out and logged). `progress` gets the text shown while each clip is transcoded.
    static func toolOutputAttachments(_ output: ModelToolOutput, toolName interfaceName: String, progress: (String) -> Void) async -> [RichEditorView.Object.Attachment] {
        var objects: [RichEditorView.Object.Attachment] = output.images.map { image in
            let stored = ImageAttachmentProcessor.process(data: image.data)?.data ?? image.data
            return .init(type: .image, name: String(localized: "Tool Provided Image"), previewImage: ImageAttachmentProcessor.previewData(for: stored) ?? stored, imageRepresentation: stored, textRepresentation: "", storageSuffix: UUID().uuidString)
        }
        for (index, audio) in output.audio.enumerated() {
            progress(String(localized: "Transcoding audio attachment \(index + 1)"))
            do {
                let ext = audio.mimeType.flatMap { UTType(mimeType: $0)?.preferredFilenameExtension }
                let transcoded = try await AudioTranscoder.transcode(data: audio.data, fileExtension: ext)
                objects.append(try await RichEditorView.Object.Attachment.makeAudioAttachment(transcoded: transcoded, storage: nil, suggestedName: audio.name))
            } catch { Logger.model.errorFile("failed to process audio attachment from tool \(interfaceName): \(error.logCode)") }
        }
        return objects
    }
}
