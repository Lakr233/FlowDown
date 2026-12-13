import Foundation
import Storage

/// Text of one saved chat message, whether loaded as a full `Message` row or as a lightweight text record.
protocol ConversationTextEntry {
    var id: String { get }
    var role: Message.Role { get }
    var creation: Date { get }
    var document: String { get }
    var reasoningContent: String { get }
}

extension Message: ConversationTextEntry {}
extension MessageTextRecord: ConversationTextEntry {}

/// Read-only access to saved conversation text, shared by the Shortcuts actions and the conversation model tools.
/// Storage only returns rows that are not removed, so deleted conversations and messages never show up here.
enum ConversationArchive {
    static let chatRoles: Set<Message.Role> = [.user, .assistant]

    /// Failed replies, and assistant turns with nothing to show such as turns that only called tools.
    static let hiddenReplies = HiddenReplyFilter(failurePrefix: ReplyErrorDocument.prefix, placeholders: MessageListView.emptyReplyPlaceholders)

    static func chatMessages(in conversationID: Conversation.ID) -> [Message] {
        sdb.listMessages(within: conversationID).filter { chatRoles.contains($0.role) }
    }

    /// With `hidesEmptyAndFailedReplies` the `hiddenReplies` are left out and placeholder replies read as empty, so only what a person sees remains.
    /// Off by default, which keeps every chat message.
    static func chatMessageTexts(in conversationID: Conversation.ID, includesReasoning: Bool = true, hidesEmptyAndFailedReplies: Bool = false) -> [MessageTextRecord] {
        sdb.listMessageTexts(
            within: conversationID, roles: chatRoles, includesReasoning: includesReasoning,
            hiding: hidesEmptyAndFailedReplies ? hiddenReplies : nil,
        )
    }

    /// Chat message count and latest message time per conversation; `hidesEmptyAndFailedReplies` counts what `chatMessageTexts` returns without reasoning.
    static func chatMessageActivity(hidesEmptyAndFailedReplies: Bool = false) -> [Conversation.ID: ConversationMessageActivity] {
        sdb.messageActivity(roles: chatRoles, hiding: hidesEmptyAndFailedReplies ? hiddenReplies : nil)
    }

    struct TranscriptOptions {
        var includesReasoning = true
        var attachmentNames: [Message.ID: [String]] = [:]
        var dateFormatter: DateFormatter = ConversationArchive.shortDateFormatter()
    }

    static func shortDateFormatter() -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = .current
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        return formatter
    }

    /// What separates the title and the messages in a transcript.
    static let transcriptSeparator = "\n\n"

    static func transcript(title: String, messages: [some ConversationTextEntry], options: TranscriptOptions = .init()) -> String {
        var transcript: [String] = title.nilIfEmpty.map { ["# \($0)"] } ?? []
        for message in messages {
            transcript.append(transcriptEntry(for: message, options: options))
        }
        return transcript.joined(separator: transcriptSeparator)
    }

    /// One message as a transcript shows it: the role and time in bold, then its text, reasoning and attachment names.
    static func transcriptEntry(for message: some ConversationTextEntry, options: TranscriptOptions) -> String {
        let role = message.role == .user ? String(localized: "User") : String(localized: "Assistant")
        var parts: [String] = []
        if let content = message.document.nilIfEmpty { parts.append(content) }
        if options.includesReasoning, message.role == .assistant, let reasoning = message.reasoningContent.nilIfEmpty {
            parts.append(String(localized: "(Reasoning) \(reasoning)"))
        }
        if let names = options.attachmentNames[message.id], !names.isEmpty {
            let list = names.map { $0.nilIfEmpty ?? String(localized: "Attachment") }.joined(separator: ", ")
            parts.append(String(localized: "Attachments: \(list)"))
        }
        return "**\(role)** [\(options.dateFormatter.string(from: message.creation))]\n\(parts.joined(separator: "\n\n"))"
    }

    /// The newest assistant reply that has content; falls back to its reasoning only when `includesReasoning` is set.
    static func latestReply(in messages: [some ConversationTextEntry], includesReasoning: Bool = true) -> String? {
        for message in messages.filter({ $0.role == .assistant }).reversed() {
            let document = message.document.nilIfEmpty
            if let document, !MessageListView.emptyReplyPlaceholders.contains(document) { return document }
            if includesReasoning, let reasoning = message.reasoningContent.nilIfEmpty { return reasoning }
            if let document { return document }
        }
        return nil
    }
}

extension Message {
    func matches(keyword: String) -> Bool {
        let lower = keyword.lowercased()
        return document.lowercased().contains(lower) || reasoningContent.lowercased().contains(lower)
    }
}
