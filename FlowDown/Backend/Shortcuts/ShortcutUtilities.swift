import AppIntents
import Foundation
import PDFKit
import Storage
import UniformTypeIdentifiers

extension IntentDialog {
    static func verbatim(_ text: String) -> IntentDialog { IntentDialog(.init(stringLiteral: text)) }
}

enum ShortcutEnvironmentGuard {
    static func ensureBootstrapped() throws {
        guard AppEnvironment.isBootstrapped else { throw ShortcutError.appNotReady }
    }
}

/// Coordinates deterministic auto-send handoff from `ShowAndSendConversationIntent` to `ChatView`.
@MainActor
final class ShortcutPendingSendCoordinator {
    static let shared = ShortcutPendingSendCoordinator()
    private(set) var pendingConversationID: Conversation.ID?

    private init() {}

    func markPendingSend(for conversationID: Conversation.ID) {
        pendingConversationID = conversationID
        NotificationCenter.default.post(name: NSNotification.Name("TriggerSendMessage"), object: conversationID)
    }

    func consumePendingSend(for conversationID: Conversation.ID) -> Bool {
        guard pendingConversationID == conversationID else { return false }
        pendingConversationID = nil
        return true
    }

    func reset() { pendingConversationID = nil }
}

enum ShortcutFileReader {
    static let maxTextAttachmentLength = 1_000_000

    static func readData(from file: IntentFile) throws -> Data {
        if !file.data.isEmpty { return file.data }
        guard let url = file.fileURL else { return Data() }
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        return try Data(contentsOf: url, options: .mappedIfSafe)
    }

    static func readNonEmptyData(from file: IntentFile, invalidError: ShortcutError) throws -> Data {
        guard let data = try? readData(from: file), !data.isEmpty else { throw invalidError }
        return data
    }

    static func inferredFileExtension(from file: IntentFile) -> String? {
        file.fileURL?.pathExtension.nilIfEmpty ?? file.filename.nilIfEmpty.flatMap { ($0 as NSString).pathExtension.nilIfEmpty }
    }

    static func transcodeAudio(from file: IntentFile, output: AudioTranscoder.OutputFormat) async throws -> AudioTranscoder.Result {
        let data = try readNonEmptyData(from: file, invalidError: .invalidAudio)
        do {
            return try await AudioTranscoder.transcode(data: data, fileExtension: inferredFileExtension(from: file), output: output)
        } catch {
            throw ShortcutError.invalidAudio
        }
    }

    static func readTextAttachment(from file: IntentFile) throws -> RichEditorView.Object.Attachment {
        let data = try readNonEmptyData(from: file, invalidError: .invalidAttachment)
        let name = file.filename.nilIfEmpty ?? file.fileURL?.lastPathComponent.nilIfEmpty ?? String(localized: "Attachment")
        let ext = inferredFileExtension(from: file)?.lowercased()
        let isPDF = ext == "pdf" || file.type?.conforms(to: .pdf) == true
        let decodedText = isPDF
            ? PDFDocument(data: data)?.string
            : [String.Encoding.utf8, .utf16, .isoLatin1].lazy.compactMap { String(data: data, encoding: $0) }.first
        guard let text = decodedText?.nilIfEmpty, text.count <= maxTextAttachmentLength else { throw ShortcutError.invalidAttachment }
        return RichEditorView.Object.Attachment(
            type: .text,
            name: name,
            previewImage: Data(),
            imageRepresentation: Data(),
            textRepresentation: text,
            storageSuffix: UUID().uuidString + (ext.map { ".\($0)" } ?? ".txt"),
        )
    }
}

enum ShortcutUtilities {
    static func latestConversationTranscript() throws -> String {
        try ShortcutEnvironmentGuard.ensureBootstrapped()
        guard let latest = sdb.conversationList().first else { throw ShortcutUtilitiesError.conversationNotFound }
        return try conversationTranscript(for: latest)
    }

    static func conversationTranscript(for conversation: Conversation) throws -> String {
        try ShortcutEnvironmentGuard.ensureBootstrapped()
        let messages = sdb.listMessages(within: conversation.id).filter { [.user, .assistant].contains($0.role) }
        guard !messages.isEmpty else { throw ShortcutUtilitiesError.conversationHasNoMessages }

        var transcript: [String] = conversation.title.nilIfEmpty.map { ["# \($0)"] } ?? []
        let formatter = DateFormatter()
        formatter.locale = .current
        formatter.dateStyle = .short
        formatter.timeStyle = .short

        for message in messages {
            let role = message.role == .user ? String(localized: "User") : String(localized: "Assistant")
            var parts: [String] = []
            if let content = message.document.nilIfEmpty { parts.append(content) }
            if message.role == .assistant, let reasoning = message.reasoningContent.nilIfEmpty {
                parts.append(String(localized: "(Reasoning) \(reasoning)"))
            }
            transcript.append("**\(role)** [\(formatter.string(from: message.creation))]\n\(parts.joined(separator: "\n\n"))")
        }
        return transcript.joined(separator: "\n\n")
    }

    static func latestReply(for conversation: Conversation) throws -> String {
        try ShortcutEnvironmentGuard.ensureBootstrapped()
        for message in sdb.listMessages(within: conversation.id).filter({ $0.role == .assistant }).reversed() {
            let document = message.document.nilIfEmpty
            if let document, !MessageListView.emptyReplyPlaceholders.contains(document) { return document }
            if let reasoning = message.reasoningContent.nilIfEmpty { return reasoning }
            if let document { return document }
        }
        throw ShortcutUtilitiesError.conversationHasNoReplies
    }

    static func newConversationURL(initialMessage: String?) throws -> URL {
        let allowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))
        let payload = (initialMessage?.isEmpty == false ? initialMessage : nil) ?? " "
        guard let encoded = payload.addingPercentEncoding(withAllowedCharacters: allowed) else { throw ShortcutUtilitiesError.invalidMessageEncoding }
        guard let url = URL(string: "flowdown://new/\(encoded)") else { throw ShortcutUtilitiesError.unableToCreateURL }
        return url
    }

    static func uniqueNonEmpty(_ values: [String], orThrow error: ShortcutError) throws -> [String] {
        var ordered: [String] = []
        var seen: Set<String> = []
        for value in values {
            guard let trimmed = value.nilIfEmpty else { continue }
            let key = trimmed.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            if seen.insert(key).inserted { ordered.append(trimmed) }
        }
        guard !ordered.isEmpty else { throw error }
        return ordered
    }
}
