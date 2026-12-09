//
//  ConversationSession+BuildMessages.swift
//  FlowDown
//
//  Created by 秋星桥 on 3/19/25.
//

import ChatClientKit
import Foundation
import Storage

extension ConversationSession {
    func buildInitialRequestMessages(
        _ requestMessages: inout [ChatRequestBody.Message],
        _ modelCapabilities: Set<ModelCapabilities>,
        contextPlacement: ConversationSystemPromptBuilder.ContextPlacement = .finalUserMessage,
        includeDynamicSystemInfo: Bool = ModelManager.shared.includeDynamicSystemInfo,
    ) async {
        let stored = messages
        for (index, message) in stored.enumerated() {
            switch message.role {
            case .system:
                guard !message.document.isEmpty else { continue }
                requestMessages.append(.system(content: .text(message.document)))
            case .user:
                let attachments: [RichEditorView.Object.Attachment] = attachments(for: message.objectId).compactMap {
                    guard let type = RichEditorView.Object.Attachment.AttachmentType(rawValue: $0.type) else {
                        return nil
                    }
                    return .init(
                        type: type,
                        name: $0.name,
                        previewImage: $0.previewImageData,
                        imageRepresentation: $0.imageRepresentation,
                        textRepresentation: $0.representedDocument,
                        storageSuffix: $0.storageSuffix,
                    )
                }
                let attachmentMessages = await makeMessageFromAttachments(
                    attachments,
                    modelCapabilities: modelCapabilities,
                )
                requestMessages.append(contentsOf: attachmentMessages)
                if !message.document.isEmpty {
                    let timestamp: String? = (includeDynamicSystemInfo && contextPlacement == .finalUserMessage)
                        ? promptTimestamp(of: message)
                        : nil
                    let text = ConversationSystemPromptBuilder.userMessageText(
                        message.document,
                        timestamp: timestamp,
                    )
                    requestMessages.append(.user(content: .text(text)))
                } else {
                    assertionFailure()
                }
            case .assistant:
                guard !message.document.isEmpty else { continue }
                // Reasoning rides along for preserved-thinking models; the
                // encoder drops it unless the model opted in.
                let reasoning = message.reasoningContent.trimmingCharacters(in: .whitespacesAndNewlines)
                if documentIsPlaceholder(message),
                   stored.indices.contains(index + 1),
                   replaysStoredToolCall(stored[index + 1])
                {
                    // The tool call replayed next carries this turn; send the
                    // reasoning without the UI placeholder text. Without that
                    // row (deleted, or cancelled before it was made) the text
                    // stays, so the turn never goes out empty.
                    guard !reasoning.isEmpty else { continue }
                    requestMessages.append(.assistant(content: nil, reasoning: reasoning))
                    continue
                }
                requestMessages.append(.assistant(
                    content: .text(message.document),
                    reasoning: reasoning.isEmpty ? nil : reasoning,
                ))
            case .webSearch:
                let searchResults = message.webSearchStatus.searchResults.enumerated().map { offset, result in
                    """
                    <index>\(offset + 1)</index>
                    <title>\(result.title)</title>
                    <url>\(result.url.absoluteString)</url>
                    <content>\(result.toolResult)</content>
                    """
                }
                guard let replay = await replayStoredToolCall(
                    from: message,
                    output: searchResults.joined(separator: "\n"),
                    emptyOutput: String(localized: "Search completed with no results"),
                ) else { continue }
                requestMessages.append(contentsOf: replay)
            case .toolHint:
                guard let replay = await replayStoredToolCall(
                    from: message,
                    output: message.toolStatus.message,
                    emptyOutput: String(localized: "Tool executed successfully with no output"),
                ) else { continue }
                requestMessages.append(contentsOf: replay)
            default:
                continue
            }
        }
    }

    /// Replays a stored tool call as the provider expects to see it: the
    /// assistant turn that requested the call, followed by the tool turn that
    /// carries its output. Providers such as Azure reject a tool turn whose
    /// preceding call has no `arguments` ("Missing required parameter:
    /// 'input[n].arguments'"), so the call goes out with its arguments.
    /// Returns nil when the stored request cannot be decoded, such as rows
    /// from the retired pre-action web search; the row is then skipped so the
    /// turns after it still reach the model.
    private func replayStoredToolCall(
        from message: Message,
        output: String,
        emptyOutput: String,
    ) async -> [ChatRequestBody.Message]? {
        guard let toolRequest = decodeToolRequestFromToolMessage(message) else { return nil }
        let normalized = await normalizeStoredToolRequest(toolRequest)
        let isEmpty = output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return [
            .assistant(content: nil, toolCalls: [
                .init(
                    id: normalized.id,
                    function: .init(name: normalized.name, arguments: normalized.args),
                ),
            ]),
            .tool(content: .text(isEmpty ? emptyOutput : output), toolCallID: normalized.id),
        ]
    }

    func encodeAdditionalInfoAndAttachToMessage(_ message: Message, dic: [String: Any]) {
        var existing = metadataDictionary(of: message) ?? [:]
        for (key, value) in dic {
            existing[key] = value
        }
        let data = try? JSONSerialization.data(withJSONObject: existing, options: [.fragmentsAllowed])
        message.update(\.metadata, to: data)
        logger.debugFile("[*] encoded additional info to message \(message.objectId) with value \(dic)")
    }

    func removeAdditionalInfoKeys(_ keys: [String], from message: Message) {
        guard var existing = metadataDictionary(of: message) else { return }
        var changed = false
        for key in keys where existing.removeValue(forKey: key) != nil {
            changed = true
        }
        guard changed else { return }
        let data: Data? = existing.isEmpty
            ? nil
            : (try? JSONSerialization.data(withJSONObject: existing, options: [.fragmentsAllowed]))
        message.update(\.metadata, to: data)
    }

    // MARK: - Prompt Timestamp

    private static let promptTimestampMetadataKey = "prompt_timestamp"

    /// Freezes the minute-precision timestamp string in `Message.metadata` so
    /// replaying this user message on future turns emits identical bytes.
    func recordPromptTimestamp(_ timestamp: String, on message: Message) {
        let trimmed = timestamp.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        encodeAdditionalInfoAndAttachToMessage(message, dic: [
            Self.promptTimestampMetadataKey: trimmed,
        ])
    }

    /// Returns the frozen prompt timestamp recorded when this user message was
    /// sent, or nil for legacy messages and attachment holders.
    func promptTimestamp(of message: Message) -> String? {
        guard message.role == .user, !isAttachmentHolder(message) else { return nil }
        guard let timestamp = metadataDictionary(of: message)?[Self.promptTimestampMetadataKey] as? String else {
            return nil
        }
        let trimmed = timestamp.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    // MARK: - Previous Versions

    private static let previousVersionsMetadataKey = "previous_versions"
    private static let versionCreatedAtMetadataKey = "version_created_at"

    func previousVersions(of message: Message) -> [AssistantReplyVersion] {
        guard message.role == .assistant else { return [] }
        return AssistantReplyVersion.decodeJSONArray(
            metadataDictionary(of: message)?[Self.previousVersionsMetadataKey],
        )
    }

    func encodePreviousVersions(_ versions: [AssistantReplyVersion], on message: Message) {
        let normalized = AssistantReplyVersion.normalized(versions)
        if normalized.isEmpty {
            removeAdditionalInfoKeys([Self.previousVersionsMetadataKey], from: message)
            return
        }
        guard let encoded = AssistantReplyVersion.encodeJSONArray(normalized) else { return }
        encodeAdditionalInfoAndAttachToMessage(message, dic: [
            Self.previousVersionsMetadataKey: encoded,
        ])
    }

    func currentVersionCreatedAt(of message: Message) -> Date {
        if let ms = metadataDictionary(of: message)?[Self.versionCreatedAtMetadataKey] as? NSNumber {
            return Date(timeIntervalSince1970: ms.doubleValue / 1000.0)
        }
        return message.creation
    }

    func makeReplyVersion(from message: Message) -> AssistantReplyVersion? {
        guard message.role == .assistant else { return nil }
        let trimmed = message.document.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !documentIsPlaceholder(message),
              !MessageListView.emptyReplyPlaceholders.contains(trimmed),
              ReplyErrorDocument.description(in: trimmed, isStreaming: false) == nil
        else { return nil }
        return AssistantReplyVersion(
            document: message.document,
            reasoningContent: message.reasoningContent,
            thinkingDuration: message.thinkingDuration,
            createdAt: currentVersionCreatedAt(of: message),
        )
    }

    /// Captures the replaced assistant reply (plus any earlier versions it
    /// already carried) before a retry clears the turn.
    func capturedPreviousVersionsForRetry(
        triggeredBy messageIdentifier: Message.ID,
        nearestUserMessage: Message,
    ) -> [AssistantReplyVersion] {
        let replacedAssistant: Message? = {
            if let triggered = self.message(for: messageIdentifier), triggered.role == .assistant {
                return triggered
            }
            guard let userIndex = messages.firstIndex(where: { $0.objectId == nearestUserMessage.objectId }) else {
                return nil
            }
            var candidate: Message?
            for message in messages[(userIndex + 1)...] {
                if message.role == .user, !isAttachmentHolder(message) {
                    break
                }
                if message.role == .assistant,
                   makeReplyVersion(from: message) != nil || !previousVersions(of: message).isEmpty
                {
                    candidate = message
                }
            }
            return candidate
        }()

        guard let replacedAssistant else { return [] }
        var versions = previousVersions(of: replacedAssistant)
        if let current = makeReplyVersion(from: replacedAssistant) {
            versions.insert(current, at: 0)
        }
        return AssistantReplyVersion.normalized(versions)
    }

    /// Attaches carried previous versions to the final non-empty assistant
    /// reply created for the turn that started with `userMessageID`.
    func attachCarriedPreviousVersions(
        _ versions: [AssistantReplyVersion],
        afterUserMessageID userMessageID: Message.ID,
    ) {
        guard !versions.isEmpty,
              let userIndex = messages.firstIndex(where: { $0.objectId == userMessageID })
        else { return }
        guard let target = messages[(userIndex + 1)...].last(where: {
            $0.role == .assistant && makeReplyVersion(from: $0) != nil
        }) else { return }
        encodePreviousVersions(versions, on: target)
    }

    /// Swaps an earlier version into `messageIdentifier`, placing the current
    /// reply into the history so neither version is lost. Keeps `creation`
    /// untouched so conversation ordering never shifts.
    func restorePreviousVersion(id versionID: String, for messageIdentifier: Message.ID) {
        cancelCurrentTask { [self] in
            guard let message = self.message(for: messageIdentifier),
                  message.role == .assistant
            else { return }
            var versions = previousVersions(of: message)
            guard let index = versions.firstIndex(where: { $0.id == versionID }) else { return }
            let selected = versions.remove(at: index)
            if let current = makeReplyVersion(from: message) {
                versions.insert(current, at: 0)
            }
            message.update(\.document, to: selected.document)
            message.update(\.reasoningContent, to: selected.reasoningContent)
            message.update(\.thinkingDuration, to: selected.thinkingDuration)
            encodeAdditionalInfoAndAttachToMessage(message, dic: [
                Self.versionCreatedAtMetadataKey: selected.createdAt.timeIntervalSince1970 * 1000.0,
            ])
            encodePreviousVersions(versions, on: message)
            sdb.messagePut(messages: [message])
            notifyMessagesDidChange()
        }
    }

    func encodeToolRequestAndAttachToToolMessage(_ toolRequest: ToolRequest, message: Message) {
        let precoded = try? JSONEncoder().encode(toolRequest)
        let predic = try? JSONSerialization.jsonObject(
            with: precoded ?? .init(),
            options: [.fragmentsAllowed]
        ) as? [String: Any]
        encodeAdditionalInfoAndAttachToMessage(message, dic: ["tool_request": predic ?? [:]])
        logger.debugFile(
            "[*] encoded tool request \(toolRequest.name) to message \(message.objectId) with value \(predic ?? [:])"
        )
    }

    /// Marks the message's document as a UI placeholder rather than model
    /// output. Storing the text itself lets a later edit clear the mark.
    func markDocumentAsPlaceholder(_ message: Message) {
        encodeAdditionalInfoAndAttachToMessage(message, dic: ["placeholder_document": message.document])
    }

    func documentIsPlaceholder(_ message: Message) -> Bool {
        guard let placeholder = metadataDictionary(of: message)?["placeholder_document"] as? String else {
            return false
        }
        return placeholder == message.document
    }

    /// Marks a user row the pipeline added to carry generated or tool-provided
    /// attachments. It is not a prompt the user wrote, so retry skips it.
    func markAsAttachmentHolder(_ message: Message) {
        encodeAdditionalInfoAndAttachToMessage(message, dic: ["attachment_holder": true])
    }

    func isAttachmentHolder(_ message: Message) -> Bool {
        metadataDictionary(of: message)?["attachment_holder"] as? Bool ?? false
    }

    /// Whether the row replays as an assistant tool-call turn, which then
    /// merges with the assistant turn right before it.
    private func replaysStoredToolCall(_ message: Message) -> Bool {
        switch message.role {
        case .toolHint, .webSearch:
            decodeToolRequestFromToolMessage(message) != nil
        default:
            false
        }
    }

    func decodeToolRequestFromToolMessage(_ message: Message) -> ToolRequest? {
        guard let toolRequestDic = metadataDictionary(of: message)?["tool_request"],
              let data = try? JSONSerialization.data(withJSONObject: toolRequestDic, options: [.fragmentsAllowed]),
              let toolRequest = try? JSONDecoder().decode(ToolRequest.self, from: data)
        else { return nil }
        return toolRequest
    }

    /// The message metadata as a JSON object, or nil when it is missing or not a dictionary.
    private func metadataDictionary(of message: Message) -> [String: Any]? {
        guard let metadata = message.metadata else { return nil }
        return try? JSONSerialization.jsonObject(with: metadata, options: [.fragmentsAllowed]) as? [String: Any]
    }

    /// Repairs a stored call's arguments against the definition the tool
    /// would be offered with now, `reason` included.
    func normalizeStoredToolRequest(_ request: ToolRequest) async -> ToolRequest {
        let definition = await ModelToolsManager.shared.makeToolSet().definition(named: request.name)
        return ToolCallArgumentRepair.normalize(request: request, using: definition.map { [$0] })
    }

    func makeMessageFromAttachments(
        _ attachments: [RichEditorView.Object.Attachment],
        modelCapabilities: Set<ModelCapabilities>,
    ) async -> [ChatRequestBody.Message] {
        let supportsVision = modelCapabilities.contains(.visual)
        let supportsAudio = modelCapabilities.contains(.auditory)
        var result: [ChatRequestBody.Message] = []
        for attach in attachments {
            if let message = await processAttachments(
                attach,
                supportsVision: supportsVision,
                supportsAudio: supportsAudio,
            ) {
                result.append(message)
            }
        }
        return result
    }

    private func processAttachments(
        _ attachment: RichEditorView.Object.Attachment,
        supportsVision: Bool,
        supportsAudio: Bool,
    ) async -> ChatRequestBody.Message? {
        switch attachment.type {
        case .text:
            return .user(
                content: .text(["[\(attachment.name)]", attachment.textRepresentation].joined(separator: "\n"))
            )
        case .image:
            if supportsVision {
                guard let image = UIImage(data: attachment.imageRepresentation),
                      let base64 = image.pngBase64String(),
                      let url = URL(string: "data:image/png;base64,\(base64)")
                else {
                    assertionFailure()
                    return nil
                }
                var parts: [ChatRequestBody.Message.ContentPart] = [.imageURL(url)]
                if !attachment.textRepresentation.isEmpty {
                    parts.append(.text(attachment.textRepresentation))
                }
                return .user(content: .parts(parts))
            } else {
                guard !attachment.textRepresentation.isEmpty else {
                    logger.infoFile("[-] image attachment ignored because not processed")
                    return nil
                }
                return .user(
                    content: .text(["[\(attachment.name)]", attachment.textRepresentation].joined(separator: "\n"))
                )
            }
        case .audio:
            if supportsAudio {
                let data = attachment.imageRepresentation
                // treat this data as m4a, process to transcoding what's so ever
                do {
                    let content = try await AudioTranscoder.transcode(
                        data: data,
                        fileExtension: "m4a",
                        output: .compressedQualityWAV
                    )
                    let base64 = content.data.base64EncodedString()
                    var parts: [ChatRequestBody.Message.ContentPart] = [
                        .audioBase64(base64, format: "wav"),
                    ]
                    let description = attachment.textRepresentation.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !description.isEmpty {
                        parts.append(.text(["[\(attachment.name)]", description].joined(separator: "\n")))
                    } else {
                        parts.append(.text("[\(attachment.name)]"))
                    }
                    return .user(content: .parts(parts))
                } catch {
                    logger.errorFile("[-] audio attachment transcoding failed: \(error.localizedDescription)")
                    return .user(
                        content: .text(
                            "Audio attachment \"\(attachment.name)\" was skipped because transcoding failed."
                        )
                    )
                }
            } else {
                let description = attachment.textRepresentation.trimmingCharacters(in: .whitespacesAndNewlines)
                if description.isEmpty {
                    let fallback = String(localized: "Audio attachment \"\(attachment.name)\" was skipped because the active model does not support audio input.")
                    return .user(content: .text(fallback))
                } else {
                    return .user(content: .text(["[\(attachment.name)]", description].joined(separator: "\n")))
                }
            }
        }
    }
}
