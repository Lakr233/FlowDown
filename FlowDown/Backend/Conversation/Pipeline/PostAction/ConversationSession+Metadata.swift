import ChatClientKit
import Foundation
import Storage

extension String {
    var collapsedWhitespace: String { split(whereSeparator: \.isWhitespace).joined(separator: " ") }
}

enum ConversationFallbackTitle {
    static let lengthLimit = 50

    static func make(from text: String) -> String? {
        let collapsed = text.collapsedWhitespace
        guard !collapsed.isEmpty else { return nil }
        return collapsed.count <= lengthLimit ? collapsed : collapsed.prefix(lengthLimit).trimmingCharacters(in: .whitespaces) + "…"
    }

    static func isDefault(_ title: String) -> Bool {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || trimmed == String(localized: "Conversation") || defaultTitles.contains(trimmed)
    }

    static func isAttachmentCaption(_ text: String) -> Bool {
        attachmentCaptionFormats.contains { prefix, suffix in
            text.count > prefix.count + suffix.count && text.hasPrefix(prefix) && text.hasSuffix(suffix)
                && text.dropFirst(prefix.count).dropLast(suffix.count).allSatisfy { $0.isASCII && $0.isNumber }
        }
    }

    private static let defaultTitles = Set(localizedValues(forKey: "Conversation").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) })
    private static let attachmentCaptionFormats: [(prefix: String, suffix: String)] = localizedValues(forKey: "Attached %lld Documents").compactMap { format in
        format.range(of: "%lld").map { (String(format[..<$0.lowerBound]), String(format[$0.upperBound...])) }
    }

    private static func localizedValues(forKey key: String) -> Set<String> {
        var values: Set<String> = [key]
        for localization in Bundle.main.localizations {
            if let path = Bundle.main.path(forResource: localization, ofType: "lproj"), let bundle = Bundle(path: path) {
                values.insert(bundle.localizedString(forKey: key, value: nil, table: nil))
            }
        }
        return values
    }
}

struct ConversationMetadata: Equatable {
    let title: String?
    let icon: String?
    var hasGeneratedContent: Bool { title != nil || icon != nil }
}

enum ConversationMetadataToolCall {
    static let name = "save_conversation_metadata"
    static let titleLengthLimit = 32

    static var definition: ChatRequestBody.Tool {
        .function(
            name: name,
            description: "Save the generated title and icon for the conversation.",
            parameters: [
                "type": "object",
                "properties": [
                    "title": ["type": "string", "description": "A concise 3-5 word title summarizing the conversation, in the user's primary language, without any prefix, label, or markdown."],
                    "icon": ["type": "string", "description": "A single emoji character that best represents the conversation."],
                ],
                "required": ["title", "icon"],
                "additionalProperties": false,
            ],
            strict: true,
        )
    }

    private struct Arguments: Decodable {
        let title: String?
        let icon: String?
    }

    static func parse(arguments: String) -> ConversationMetadata? {
        guard let data = arguments.data(using: .utf8), let decoded = try? JSONDecoder().decode(Arguments.self, from: data) else { return nil }
        let metadata = ConversationMetadata(title: normalizedTitle(decoded.title), icon: normalizedIcon(decoded.icon))
        return metadata.hasGeneratedContent ? metadata : nil
    }

    static func normalizedTitle(_ title: String?) -> String? {
        guard var normalized = title?.nilIfEmpty else { return nil }
        if normalized.hasPrefix("**"), normalized.hasSuffix("**"), normalized.count > 4 { normalized = String(normalized.dropFirst(2).dropLast(2)) }
        guard !normalized.isEmpty else { return nil }
        return normalized.count > titleLengthLimit ? String(normalized.prefix(titleLengthLimit)) : normalized
    }

    static func normalizedIcon(_ icon: String?) -> String? {
        guard let normalized = icon?.nilIfEmpty else { return nil }
        guard normalized.count == 1 else {
            return normalized.first { ch in
                guard let scalar = ch.unicodeScalars.first else { return false }
                return scalar.properties.isEmoji && (scalar.value > 0x238C || ch.unicodeScalars.count > 1)
            }.map(String.init)
        }
        return normalized
    }
}

extension ConversationManager {
    func hasPlaceholderTitle(_ conversation: Conversation) -> Bool {
        conversation.shouldAutoRename || ConversationFallbackTitle.isDefault(conversation.title)
    }

    func applyFallbackTitle(_ title: String, to identifier: Conversation.ID) {
        guard let conversation = conversation(identifier: identifier), conversation.title != title, hasPlaceholderTitle(conversation) else { return }
        editConversation(identifier: identifier, isAutomatic: true) { [self] in
            // Asked again: this may have waited for a switch of data areas, behind the title the person gave. Of a
            // conversation that is not in the list now, that title is not known.
            if hasPlaceholderTitle($0), self.conversation(identifier: identifier) != nil { $0.update(\.title, to: title) }
        }
    }

    func applyMetadata(_ metadata: ConversationMetadata, to identifier: Conversation.ID, isAutomatic: Bool) {
        if isAutomatic, conversation(identifier: identifier)?.shouldAutoRename == false { return }
        editConversation(identifier: identifier, isAutomatic: isAutomatic) { [self] in
            // As in `applyFallbackTitle`.
            if isAutomatic, !$0.shouldAutoRename || conversation(identifier: identifier) == nil { return }
            if let title = metadata.title { $0.update(\.title, to: title) }
            if let icon = metadata.icon { $0.update(\.icon, to: ConversationIcon.data(emoji: icon)) }
            $0.update(\.shouldAutoRename, to: false)
        }
    }
}

extension ConversationSession {
    func firstMessageTitle() -> String? {
        messages.lazy
            .filter { $0.role == .user && !self.isAttachmentHolder($0) }
            .filter { self.attachments(for: $0.objectId).isEmpty || !ConversationFallbackTitle.isAttachmentCaption($0.document) }
            .compactMap { ConversationFallbackTitle.make(from: $0.document) }
            .first
    }

    func applyFallbackTitleIfNeeded() {
        if let title = firstMessageTitle() { ConversationManager.shared.applyFallbackTitle(title, to: id) }
    }

    func generateConversationMetadata() async -> ConversationMetadata? {
        let context: (userMessage: String, assistantMessage: String, model: ModelManager.ModelIdentifier)? = await MainActor.run {
            guard let userMessage = messages.last(where: { $0.role == .user })?.document,
                  let assistantMessage = conversationMessages.last(where: { $0.role == .assistant })?.document,
                  let model = models.auxiliary
            else { return nil }
            return (userMessage, assistantMessage, model)
        }
        guard let context else { return nil }
        guard ModelManager.shared.modelCapabilities(identifier: context.model).contains(.tool) else {
            Logger.model.infoFile("skipping conversation metadata generation: model has no tool call capability")
            return nil
        }

        let input: [ChatRequestBody.Message] = [
            .system(content: .text("Generate metadata for the conversation. You must call \(ConversationMetadataToolCall.name) exactly once with a title and an icon. Do not respond with plain text.")),
            .user(content: .text("[last user message]\n\(context.userMessage)\n\n[last assistant message]\n\(context.assistantMessage)")),
        ]
        do {
            // No tool_choice: thinking models reject a forced choice, so the prompt asks for the call instead.
            let response = try await ModelManager.shared.infer(with: context.model, input: input, tools: [ConversationMetadataToolCall.definition])
            guard let call = response.tools.first(where: { $0.name == ConversationMetadataToolCall.name }) else {
                Logger.model.errorFile("conversation metadata generation returned no tool call")
                return nil
            }
            guard let metadata = ConversationMetadataToolCall.parse(arguments: call.args) else {
                Logger.model.errorFile("conversation metadata generation returned unparsable arguments")
                return nil
            }
            return metadata
        } catch {
            Logger.model.errorFile("failed to generate conversation metadata: \(error.logCode)")
            return nil
        }
    }

    func updateTitleAndIcon() async {
        if let metadata = await generateConversationMetadata() {
            if metadata.title == nil { applyFallbackTitleIfNeeded() }
            ConversationManager.shared.applyMetadata(metadata, to: id, isAutomatic: true)
            return
        }
        guard let title = firstMessageTitle() else { return }
        Logger.model.infoFile("conversation title not generated; keeping the first user message")
        ConversationManager.shared.applyFallbackTitle(title, to: id)
        if shouldAutoRename { shouldAutoRename = false }
    }
}
