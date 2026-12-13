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
        Task.detached { [self] in
            while currentTask != nil { try? await Task.sleep(for: .milliseconds(100)) }
            Logger.app.infoFile("current task cancelled for conversation: \(id)")
            await MainActor.run {
                ConversationSessionManager.shared.markSessionCompleted(self.id)
                completion()
            }
        }
    }

    func checkCancellation() throws {
        guard let task = currentTask, !task.isCancelled else { throw InferenceUserCancellationError() }
    }

    func requestUpdate() async { notifyMessagesDidChange() }

    func doInfere(modelID: ModelManager.ModelIdentifier, inputObject: RichEditorView.Object, carriedPreviousVersions: [AssistantReplyVersion] = [], completion: @escaping () -> Void) {
        cancelCurrentTask { [self] in
            Logger.app.infoFile("do infere called: \(id) chat=\(ModelManager.shared.modelName(identifier: models.chat)) task=\(ModelManager.shared.modelName(identifier: models.auxiliary))")
            var backgroundTask: UIBackgroundTaskIdentifier = .invalid
            backgroundTask = UIApplication.shared.beginBackgroundTask { [weak self] in
                Logger.app.errorFile("background task expired for conversation: \(self?.id.description ?? "unknown")")
                self?.currentTask?.cancel()
                UIApplication.shared.endBackgroundTask(backgroundTask)
                backgroundTask = .invalid
            }
            currentTask = Task {
                await MainActor.run { ConversationSessionManager.shared.markSessionExecuting(id) }
                defer {
                    if backgroundTask != .invalid {
                        let taskID = backgroundTask
                        backgroundTask = .invalid
                        Task { @MainActor in UIApplication.shared.endBackgroundTask(taskID) }
                    }
                }
                showActivity()
                await requestUpdate()
                await doInfereExecute(modelID: modelID, inputObject: inputObject, carriedPreviousVersions: carriedPreviousVersions)
                self.currentTask = nil
                await MainActor.run {
                    ConversationSessionManager.shared.markSessionCompleted(id)
                    ConversationSessionManager.shared.resolvePendingRefresh(for: id)
                    completion()
                }
            }
        }
    }

    private nonisolated func doInfereExecute(modelID: ModelManager.ModelIdentifier, inputObject: RichEditorView.Object, carriedPreviousVersions: [AssistantReplyVersion] = []) async {
        let modelCapabilities = ModelManager.shared.modelCapabilities(identifier: modelID)
        assert(models.chat != nil)
        await MainActor.run { UIApplication.shared.isIdleTimerDisabled = true }
        save()

        var requestMessages: [ChatRequestBody.Message] = []
        await buildInitialRequestMessages(&requestMessages, modelCapabilities, contextPlacement: ConversationSystemPromptBuilder.contextPlacement(for: modelID))

        var turnUserMessageID: Message.ID?
        do {
            try await doInfereExecuteCore(inputObject, modelCapabilities, &requestMessages, modelID, turnUserMessageID: &turnUserMessageID)
        } catch {
            logger.errorFile("\(error.localizedDescription)")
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
        await MainActor.run { UIApplication.shared.isIdleTimerDisabled = false }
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
        Logger.app.infoFile("request link content index: \(index) for url: \(url)")
        return index
    }

    private func appendHint(_ text: String) async {
        appendNewMessage(role: .hint) { $0.update(\.document, to: text) }
        await requestUpdate()
    }

    private func doInfereExecuteCore(
        _ object: RichEditorView.Object, _ modelCapabilities: Set<ModelCapabilities>,
        _ requestMessages: inout [ChatRequestBody.Message], _ modelID: ModelManager.ModelIdentifier,
        turnUserMessageID: inout Message.ID?,
    ) async throws {
        let modelName = ModelManager.shared.modelName(identifier: modelID)
        let modelContextLength = ModelManager.shared.modelContextLength(identifier: modelID)
        let modelWillExecuteTools = if case let .bool(value) = object.options[.tools] { value } else { false }
        if modelWillExecuteTools { assert(modelCapabilities.contains(.tool)) }

        try checkCancellation()
        showActivity()
        let sentTimestamp = Date().promptDateTime()
        let userMessage = appendNewMessage(role: .user)
        turnUserMessageID = userMessage.objectId
        userMessage.update(\.document, to: object.text)
        recordPromptTimestamp(sentTimestamp, on: userMessage)

        addAttachments(object.attachments, to: userMessage)
        await requestUpdate()
        updateAttachments(object.attachments, for: userMessage)
        save()
        applyFallbackTitleIfNeeded()

        try checkCancellation()
        await noteImagesRequiringVisualInput(object.attachments, modelCapabilities: modelCapabilities)
        if !object.attachments.isEmpty {
            showActivity(String(localized: "Processing Attachments"))
            requestMessages.append(contentsOf: await makeMessageFromAttachments(object.attachments, modelCapabilities: modelCapabilities))
            save()
        }
        if MCPService.shared.hasEnabledServers {
            showActivity(String(localized: "Preparing Model Context"))
            let mcpErrors = await MCPService.shared.prepareForConversation { [weak self] in self?.showActivity($0) }
            try checkCancellation()
            await noteMCPAuthorizationProblems(mcpErrors)
            showActivity(String(localized: "Preparing Model Context"))
        }

        let toolSet: ModelToolSet = modelWillExecuteTools ? await ModelToolsManager.shared.makeToolSet() : .empty
        await ConversationSystemPromptBuilder.appendMessages(
            to: &requestMessages,
            input: .init(userText: object.text, modelName: modelName, modelWillExecuteTools: modelWillExecuteTools, userMessageTimestamp: sentTimestamp, contextPlacement: ConversationSystemPromptBuilder.contextPlacement(for: modelID)),
            dependencies: .live(),
        )
        try checkCancellation()
        if try removeOutOfContextContents(&requestMessages, toolSet.definitions, modelContextLength, preservesReasoning: modelCapabilities.contains(.preservedThinking)) {
            await appendHint(String(localized: "Some messages have been removed to fit the model context length."))
        }
        try checkCancellation()
        save()

        var shouldContinue = false
        var toolRounds = 0
        repeat {
            shouldContinue = try await doMainInferenceOnce(modelID, &requestMessages, toolSet, modelWillExecuteTools, shouldContinue)
            save()
            if shouldContinue {
                toolRounds += 1
                if toolRounds >= Self.toolRoundLimit {
                    await appendHint(String(localized: "Stopped after \(toolRounds) rounds of tool calls."))
                    shouldContinue = false
                }
            }
        } while shouldContinue

        await requestUpdate()
        Logger.app.infoFile("inference done")
        try checkCancellation()
        if shouldAutoRename { await updateTitleAndIcon() }
    }

    func noteMCPAuthorizationProblems(_ errors: [Swift.Error]) async {
        var appended = false
        for case let mcpError as MCPError in errors {
            switch mcpError {
            case .signInRequired, .clientIDRequired, .authorizationUnsupported:
                if mcpAuthorizationHintsShown.insert(mcpError.localizedDescription).inserted {
                    appendNewMessage(role: .hint) { $0.update(\.document, to: mcpError.localizedDescription) }
                    appended = true
                }
            default: break
            }
        }
        if appended { await requestUpdate() }
    }

    private func append(_ value: String, of message: Message, to keyPath: KeyPath<Message, String>) async {
        let current = message[keyPath: keyPath]
        let updated = current + value
        message.update(keyPath, to: updated)
        let delta = updated.count - current.count
        guard delta > 0 else { return }
        recordVisibleProgress()
        await MainActor.run { ConversationSessionManager.shared.countIncomingTokens(delta) }
    }

    func doMainInferenceOnce(_ modelID: ModelManager.ModelIdentifier, _ requestMessages: inout [ChatRequestBody.Message], _ toolSet: ModelToolSet, _ modelWillExecuteTools: Bool, _ isImmediateFollowUpAfterToolCall: Bool) async throws -> Bool {
        await requestUpdate()
        showActivity()
        let message = appendNewMessage(role: .assistant)
        encodeAdditionalInfoAndAttachToMessage(message, dic: ["model_id": modelID])
        let tools = toolSet.definitions
        let stream = try await ModelManager.shared.streamingInfer(with: modelID, input: requestMessages, tools: tools)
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
                addAttachments([.init(type: .image, name: name, previewImage: imageContent.data, imageRepresentation: imageContent.data, textRepresentation: "", storageSuffix: UUID().uuidString)], to: holder)
                await requestUpdate()
            }
            if !message.document.isEmpty { stopThinking(for: message.objectId) } else if !message.reasoningContent.isEmpty { startThinking(for: message.objectId) }
            await requestUpdate()
        }
        stopThinking(for: message.objectId)
        await requestUpdate()

        if !message.document.isEmpty {
            logger.infoFile("\(message.document)")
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
        guard !pendingToolCalls.isEmpty else { return false }
        try await performToolCalls(pendingToolCalls, toolSet: toolSet, modelID: modelID, requestMessages: &requestMessages)
        return true
    }

    func performToolCalls(_ requests: [ToolRequest], toolSet: ModelToolSet, modelID: ModelManager.ModelIdentifier, requestMessages: inout [ChatRequestBody.Message]) async throws {
        showActivity(String(localized: "Utilizing tool call"))
        var deferredAttachments: [ChatRequestBody.Message] = []
        for request in requests {
            try checkCancellation()
            let (result, attachmentMessages) = try await performToolCall(request, toolSet: toolSet, modelID: modelID)
            requestMessages.append(.tool(content: .text(result), toolCallID: request.id))
            deferredAttachments.append(contentsOf: attachmentMessages)
        }
        requestMessages.append(contentsOf: deferredAttachments)
        await requestUpdate()
    }

    private func performToolCall(_ request: ToolRequest, toolSet: ModelToolSet, modelID: ModelManager.ModelIdentifier) async throws -> (String, [ChatRequestBody.Message]) {
        guard let call = toolSet.resolve(request) else {
            Logger.chatService.errorFile("unable to find tool for request: \(request.name)")
            let row = appendNewMessage(role: .toolHint)
            encodeToolRequestAndAttachToToolMessage(request, message: row)
            row.update(\.toolStatus, to: .init(name: request.name, state: ToolCallState.failed, message: String(localized: "Unable to process tool request with name: \(request.name)")))
            await requestUpdate()
            return ("No tool named \(request.name) is available. Call one of the provided tools instead.", [])
        }
        let tool = call.tool
        showActivity(String(localized: "Utilizing tool: \(tool.interfaceName)"))
        let row = appendNewMessage(role: tool.transcriptRole)
        encodeToolRequestAndAttachToToolMessage(request, message: row)
        if row.role == .toolHint { row.update(\.toolStatus, to: .init(name: tool.interfaceName, state: ToolCallState.running, message: "")) }
        await requestUpdate()
        hideActivity()

        do {
            if ModelToolAuthorization.needsApproval(tool) {
                let approval = await ModelToolApprovalRequest(
                    id: UUID(), toolName: tool.interfaceName, icon: tool.interfaceIcon,
                    source: (tool as? MCPTool).flatMap { MCPService.shared.server(with: $0.toolInfo.serverID)?.displayName },
                    reason: call.reason, summary: tool.approvalSummary(for: call.arguments),
                    arguments: call.arguments.json, argumentOrder: call.argumentOrder,
                    code: tool.approvalCode(for: call.arguments),
                )
                let decision = await toolApprovalGate.request(approval)
                try checkCancellation()
                guard decision == .approve else { throw ModelToolDenial() }
            }
            let output = try await tool.execute(call.arguments, context: .init(session: self, row: row))
            var text = output.text
            var attachmentMessages: [ChatRequestBody.Message] = []
            if !output.images.isEmpty || !output.audio.isEmpty {
                let attachments = await collectAttachments(of: output, from: tool)
                text = [output.text, attachments.summary].filter { $0.nilIfEmpty != nil }.joined(separator: "\n")
                attachmentMessages = await makeMessageFromAttachments(attachments.objects, modelCapabilities: ModelManager.shared.modelCapabilities(identifier: modelID))
            }
            let reported = ModelToolOutput(text: text)
            settleToolRow(row, state: ToolCallState.succeeded, message: reported.truncatedText)
            await requestUpdate()
            return (reported.modelText, attachmentMessages)
        } catch is ModelToolDenial {
            settleToolRow(row, state: ToolCallState.failed, message: String(localized: "Tool call denied."))
            await requestUpdate()
            return ("The user denied this call. Do not retry it unless the user asks you to.", [])
        } catch {
            let cancelled = error is CancellationError || error is InferenceUserCancellationError || Task.isCancelled
            settleToolRow(row, state: ToolCallState.failed, message: cancelled ? String(localized: "Cancelled by user.") : error.localizedDescription)
            save()
            await requestUpdate()
            if cancelled { throw InferenceUserCancellationError() }
            return ("Tool execution failed. Reason: \(error.localizedDescription)", [])
        }
    }

    private func settleToolRow(_ row: Message, state: Int, message: String) {
        guard row.role == .toolHint else { return assertionFailure("unexpected tool row role \(row.role)") }
        var status = row.toolStatus
        status.state = state
        status.message = message
        row.update(\.toolStatus, to: status)
    }

    private func collectAttachments(of output: ModelToolOutput, from tool: any ModelTool) async -> (objects: [RichEditorView.Object.Attachment], summary: String) {
        let collectorMessage = appendNewMessage(role: .user)
        markAsAttachmentHolder(collectorMessage)
        var objects: [RichEditorView.Object.Attachment] = output.images.map {
            .init(type: .image, name: String(localized: "Tool Provided Image"), previewImage: $0.data, imageRepresentation: $0.data, textRepresentation: "", storageSuffix: UUID().uuidString)
        }
        for (index, audio) in output.audio.enumerated() {
            showActivity(String(localized: "Transcoding audio attachment \(index + 1)"))
            do {
                let ext = audio.mimeType.flatMap { UTType(mimeType: $0)?.preferredFilenameExtension }
                let transcoded = try await AudioTranscoder.transcode(data: audio.data, fileExtension: ext)
                objects.append(try await RichEditorView.Object.Attachment.makeAudioAttachment(transcoded: transcoded, storage: nil, suggestedName: audio.name))
            } catch { Logger.model.errorFile("failed to process audio attachment from tool \(tool.interfaceName): \(error.localizedDescription)") }
        }
        let count = objects.count
        collectorMessage.update(\.document, to: String(localized: "Collected \(count) attachments from tool \(tool.interfaceName)."))
        addAttachments(objects, to: collectorMessage)
        updateAttachments(objects, for: collectorMessage)
        await requestUpdate()
        return (objects, collectorMessage.document)
    }

    func removeOutOfContextContents(_ requestMessages: inout [ChatRequestBody.Message], _ tools: [ChatRequestBody.Tool]?, _ modelContextLength: Int, preservesReasoning: Bool) throws -> Bool {
        func estimateTokens(_ input: [ChatRequestBody.Message], tools: [ChatRequestBody.Tool] = [], includingReasoning: Bool = true) -> Int {
            ModelManager.shared.calculateEstimateTokensUsingCommonEncoder(input: input, tools: tools, includingReasoning: includingReasoning)
        }
        let toolList = tools ?? []
        let estimatedTokenCount = estimateTokens(requestMessages, tools: toolList, includingReasoning: preservesReasoning)
        Logger.model.debugFile("estimated token count: \(estimatedTokenCount)")
        guard estimatedTokenCount > modelContextLength else { return false }

        let evictionUpperBound = max(0, requestMessages.count - 1)
        var indicesToEvict: [Int] = []
        var currentTokenCount = estimatedTokenCount
        for idx in 0 ..< evictionUpperBound where currentTokenCount > modelContextLength {
            if case .system = requestMessages[idx] { continue }
            indicesToEvict.append(idx)
            var candidate = requestMessages
            for evictIdx in indicesToEvict.reversed() { candidate.remove(at: evictIdx) }
            currentTokenCount = estimateTokens(candidate, tools: toolList, includingReasoning: preservesReasoning)
        }
        if var next = indicesToEvict.last.map({ $0 + 1 }) {
            while next < evictionUpperBound, case .tool = requestMessages[next] {
                indicesToEvict.append(next)
                next += 1
            }
        }
        guard !indicesToEvict.isEmpty else {
            Logger.model.errorFile("unable to remove any more messages, estimated token count: \(estimatedTokenCount)")
            throw NSError(domain: String(localized: "Inference Service"), code: 1)
        }
        Logger.model.debugFile("evicting \(indicesToEvict.count) messages at indices: \(indicesToEvict)")

        func firstLine(_ text: String) -> String { text.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty } ?? "" }
        func firstLineText(_ content: ChatRequestBody.Message.MessageContent<String, [String]>) -> String {
            switch content {
            case let .text(t): firstLine(t)
            case let .parts(p): firstLine(p.joined(separator: "\n"))
            }
        }
        func firstLineUser(_ content: ChatRequestBody.Message.MessageContent<String, [ChatRequestBody.Message.ContentPart]>) -> String {
            switch content {
            case let .text(t): firstLine(ConversationSystemPromptBuilder.strippingContextSection(from: t))
            case let .parts(parts):
                firstLine(parts.compactMap {
                    if case let .text(t) = $0 { return ConversationSystemPromptBuilder.strippingContextSection(from: t) }
                    return nil
                }.first ?? "")
            }
        }

        let summaryBudget = modelContextLength / 10
        var summaryLines: [String] = []
        var summaryTokenCount = 0
        for idx in indicesToEvict {
            let (role, lineText): (String, String) = switch requestMessages[idx] {
            case let .user(c, _): ("user", firstLineUser(c))
            case let .assistant(c, _, _): ("assistant", c.map(firstLineText) ?? "")
            case let .system(c, _): ("system", firstLineText(c))
            case let .tool(c, _): ("tool", firstLineText(c))
            case let .developer(c, _): ("developer", firstLineText(c))
            }
            guard !lineText.isEmpty else { continue }
            let line = "\(role): \(lineText)"
            let lineTokens = estimateTokens([.system(content: .text(line))])
            guard summaryTokenCount + lineTokens <= summaryBudget else { continue }
            summaryLines.append(line)
            summaryTokenCount += lineTokens
        }

        for idx in indicesToEvict.reversed() { requestMessages.remove(at: idx) }
        if !summaryLines.isEmpty {
            let summaryMessage = ChatRequestBody.Message.system(content: .text("The following messages were summarized due to context length limits:\n" + summaryLines.joined(separator: "\n")))
            let total = estimateTokens(requestMessages, tools: toolList) + estimateTokens([summaryMessage])
            if total <= modelContextLength {
                let insertionIndex = requestMessages.lastIndex {
                    if case .system = $0 { return true }
                    return false
                }.map { $0 + 1 } ?? 0
                requestMessages.insert(summaryMessage, at: insertionIndex)
            } else { Logger.model.debugFile("skipping summary insertion: would exceed context length (\(total) > \(modelContextLength))") }
        }
        return true
    }
}
