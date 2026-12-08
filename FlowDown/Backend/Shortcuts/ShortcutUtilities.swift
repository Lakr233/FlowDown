import AppIntents
import Foundation
import PDFKit
import Storage
import UIKit
import UniformTypeIdentifiers

enum ShortcutUtilitiesError: LocalizedError {
    case unableToCreateURL
    case invalidMessageEncoding
    case conversationNotFound
    case conversationHasNoMessages
    case conversationHasNoReplies

    var errorDescription: String? {
        switch self {
        case .unableToCreateURL:
            String(localized: "Unable to construct URL.")
        case .invalidMessageEncoding:
            String(localized: "Unable to encode the provided message.")
        case .conversationNotFound:
            String(localized: "No conversations were found.")
        case .conversationHasNoMessages:
            String(localized: "The latest conversation does not contain any messages.")
        case .conversationHasNoReplies:
            String(localized: "This conversation does not have any assistant replies yet.")
        }
    }
}

enum ShortcutEnvironmentGuard {
    static func ensureBootstrapped() throws {
        guard AppEnvironment.isBootstrapped else {
            throw ShortcutError.appNotReady
        }
    }
}

/// Coordinates deterministic auto-send handoff from `ShowAndSendConversationIntent`
/// to `ChatView` without relying on fragile fixed timers.
@MainActor
final class ShortcutPendingSendCoordinator {
    static let shared = ShortcutPendingSendCoordinator()

    private(set) var pendingConversationID: Conversation.ID?

    private init() {}

    func markPendingSend(for conversationID: Conversation.ID) {
        pendingConversationID = conversationID
        NotificationCenter.default.post(
            name: NSNotification.Name("TriggerSendMessage"),
            object: conversationID,
        )
    }

    func consumePendingSend(for conversationID: Conversation.ID) -> Bool {
        guard pendingConversationID == conversationID else { return false }
        pendingConversationID = nil
        return true
    }

    func reset() {
        pendingConversationID = nil
    }
}

enum ShortcutFileReader {
    static let maxTextAttachmentLength = 1_000_000

    static func readData(from file: IntentFile) throws -> Data {
        if !file.data.isEmpty {
            return file.data
        }
        guard let url = file.fileURL else {
            return Data()
        }
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                url.stopAccessingSecurityScopedResource()
            }
        }
        return try Data(contentsOf: url, options: .mappedIfSafe)
    }

    static func inferredFileExtension(from file: IntentFile) -> String? {
        if let url = file.fileURL {
            let ext = url.pathExtension.trimmingCharacters(in: .whitespacesAndNewlines)
            if !ext.isEmpty {
                return ext
            }
        }

        let filename = file.filename.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let dotIndex = filename.lastIndex(of: "."),
              dotIndex < filename.index(before: filename.endIndex)
        else { return nil }

        let suffixStart = filename.index(after: dotIndex)
        let ext = filename[suffixStart...].trimmingCharacters(in: .whitespacesAndNewlines)
        return ext.isEmpty ? nil : ext
    }

    static func readTextAttachment(from file: IntentFile) throws -> RichEditorView.Object.Attachment {
        let data = try readData(from: file)
        guard !data.isEmpty else {
            throw ShortcutError.invalidAttachment
        }

        let name = file.filename.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            ?? file.fileURL?.lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            ?? String(localized: "Attachment")

        let ext = inferredFileExtension(from: file)?.lowercased()
        let isPDF = ext == "pdf" || file.type?.conforms(to: .pdf) == true

        let decodedText: String?
        if isPDF {
            decodedText = PDFDocument(data: data)?.string
        } else {
            decodedText = decodeText(from: data)
        }

        guard let text = decodedText?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty,
              text.count <= maxTextAttachmentLength
        else {
            throw ShortcutError.invalidAttachment
        }

        return RichEditorView.Object.Attachment(
            type: .text,
            name: name,
            previewImage: Data(),
            imageRepresentation: Data(),
            textRepresentation: text,
            storageSuffix: UUID().uuidString + (ext.map { ".\($0)" } ?? ".txt"),
        )
    }

    private static func decodeText(from data: Data) -> String? {
        if let utf8 = String(data: data, encoding: .utf8) {
            return utf8
        }
        if let utf16 = String(data: data, encoding: .utf16) {
            return utf16
        }
        if let latin1 = String(data: data, encoding: .isoLatin1) {
            return latin1
        }
        return nil
    }
}

enum ShortcutUtilities {
    static func latestConversationTranscript() throws -> String {
        try ShortcutEnvironmentGuard.ensureBootstrapped()

        guard let latestConversation = sdb.conversationList().first else {
            throw ShortcutUtilitiesError.conversationNotFound
        }

        return try conversationTranscript(for: latestConversation)
    }

    static func conversationTranscript(for conversation: Conversation) throws -> String {
        try ShortcutEnvironmentGuard.ensureBootstrapped()

        let messages = sdb.listMessages(within: conversation.id)
            .filter { [.user, .assistant].contains($0.role) }

        guard !messages.isEmpty else {
            throw ShortcutUtilitiesError.conversationHasNoMessages
        }

        let title = conversation.title.trimmingCharacters(in: .whitespacesAndNewlines)
        var transcript: [String] = []
        if !title.isEmpty {
            transcript.append("# \(title)")
        }

        let formatter = DateFormatter()
        formatter.locale = .current
        formatter.dateStyle = .short
        formatter.timeStyle = .short

        for message in messages {
            let role = message.role == .user
                ? String(localized: "User")
                : String(localized: "Assistant")

            let timestamp = formatter.string(from: message.creation)
            var contentParts: [String] = []

            let mainContent = message.document.trimmingCharacters(in: .whitespacesAndNewlines)
            if !mainContent.isEmpty {
                contentParts.append(mainContent)
            }

            let reasoning = message.reasoningContent.trimmingCharacters(in: .whitespacesAndNewlines)
            if !reasoning.isEmpty, message.role == .assistant {
                contentParts.append(String(localized: "(Reasoning) \(reasoning)"))
            }

            transcript.append("**\(role)** [\(timestamp)]\n\(contentParts.joined(separator: "\n\n"))")
        }

        return transcript.joined(separator: "\n\n")
    }

    static func latestReply(for conversation: Conversation) throws -> String {
        try ShortcutEnvironmentGuard.ensureBootstrapped()

        let assistantMessages = sdb.listMessages(within: conversation.id)
            .filter { $0.role == .assistant }

        for message in assistantMessages.reversed() {
            let document = message.document.trimmingCharacters(in: .whitespacesAndNewlines)
            let reasoning = message.reasoningContent.trimmingCharacters(in: .whitespacesAndNewlines)
            if !document.isEmpty, !MessageListView.emptyReplyPlaceholders.contains(document) {
                return document
            }
            if !reasoning.isEmpty {
                return reasoning
            }
            if !document.isEmpty {
                return document
            }
        }

        throw ShortcutUtilitiesError.conversationHasNoReplies
    }

    static func newConversationURL(initialMessage: String?) throws -> URL {
        let allowedCharacters = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))
        let messageForEncoding: String = if let initialMessage, !initialMessage.isEmpty {
            initialMessage
        } else {
            " "
        }

        guard let encodedMessage = messageForEncoding.addingPercentEncoding(withAllowedCharacters: allowedCharacters)
        else {
            throw ShortcutUtilitiesError.invalidMessageEncoding
        }

        guard let url = URL(string: "flowdown://new/\(encodedMessage)") else {
            throw ShortcutUtilitiesError.unableToCreateURL
        }

        return url
    }
}
