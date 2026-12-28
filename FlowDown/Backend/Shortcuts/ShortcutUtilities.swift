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
        // A first upgrade waits for "Continue" in the app, and a reset that was closed for an answer, which a shortcut cannot wait for.
        guard AppEnvironment.isBootstrapped, !DataAreaMigrationCoordinator.shared.isAwaitingFirstUpgradeConfirmation,
              !ICloudResetRun.holdsWhatIsHere
        else {
            throw ShortcutError.appNotReady
        }
    }

    /// Waits for the conversation list, unless that waits for the person.
    static func conversationsListed() async throws {
        while ConversationManager.shared.isListingConversationFiles {
            try ensureBootstrapped()
            try await Task.sleep(for: .milliseconds(100))
        }
        await ConversationManager.shared.conversationFilesListed()
    }

    /// Waits for `.fdmodel` and `.fdmm` initial off-main loading and Keychain state refresh on cold launch.
    static func modelsLoaded() async throws {
        try ensureBootstrapped()
        try await SmallFilesCoordinator.shared.waitForInitialLoad(
            kinds: [.model, .managedModel],
            checkReady: ensureBootstrapped,
        )
        SubscriptionSessions.shared.reloadStates()
        try ensureBootstrapped()
    }

    /// Waits for `.fdtemplate` initial off-main loading on cold launch.
    static func templatesLoaded() async throws {
        try ensureBootstrapped()
        try await SmallFilesCoordinator.shared.waitForInitialLoad(
            kinds: [.template],
            checkReady: ensureBootstrapped,
        )
        try ensureBootstrapped()
    }
}

/// Coordinates deterministic auto-send handoff from `ShowAndSendConversationIntent` to `ChatView`.
@MainActor
final class ShortcutPendingSendCoordinator {
    static let shared = ShortcutPendingSendCoordinator()
    /// More than one when a send waits for a photo and another conversation is asked to send meanwhile.
    private var pendingConversationIDs: [Conversation.ID] = []
    var pendingConversationID: Conversation.ID? { pendingConversationIDs.last }

    private init() {}

    func markPendingSend(for conversationID: Conversation.ID) {
        pendingConversationIDs.removeAll { $0 == conversationID }
        pendingConversationIDs.append(conversationID)
        NotificationCenter.default.post(name: NSNotification.Name("TriggerSendMessage"), object: conversationID)
    }

    @discardableResult
    func consumePendingSend(for conversationID: Conversation.ID) -> Bool {
        guard let index = pendingConversationIDs.firstIndex(of: conversationID) else { return false }
        pendingConversationIDs.remove(at: index)
        return true
    }

    func reset() { pendingConversationIDs = [] }
}

enum ShortcutFileReader {
    static let maxTextAttachmentBytes = RichEditorView.Object.Attachment.maxTextBytes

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

    static func readTextAttachment(
        from file: IntentFile,
        stageOriginal: Bool = true,
        stagingDirectory: URL = LargeTextAttachmentStaging.directory,
    ) throws -> RichEditorView.Object.Attachment {
        let name = file.filename.nilIfEmpty ?? file.fileURL?.lastPathComponent.nilIfEmpty ?? String(localized: "Attachment")
        let ext = inferredFileExtension(from: file)?.lowercased()
        let isPDF = ext == "pdf" || file.type?.conforms(to: .pdf) == true
        if !isPDF, let url = file.fileURL {
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            if let size = LargeTextAttachmentProcessor.regularFileByteSize(at: url),
               size > Int64(maxTextAttachmentBytes)
            {
                throw ShortcutError.invalidAttachment
            }
        }
        let data = try readNonEmptyData(from: file, invalidError: .invalidAttachment)
        if !isPDF, data.count > maxTextAttachmentBytes {
            throw ShortcutError.invalidAttachment
        }
        let decodedText = isPDF
            ? PDFDocument(data: data)?.string
            : decodePlainText(from: data)
        guard let text = decodedText?.nilIfEmpty else { throw ShortcutError.invalidAttachment }
        let prepared: LargeTextAttachmentProcessor.Prepared
        do {
            prepared = try LargeTextAttachmentProcessor.prepare(
                text: text,
                preferredName: name,
                stageOriginal: stageOriginal,
                stagingDirectory: stagingDirectory,
            )
        } catch {
            throw ShortcutError.invalidAttachment
        }
        let safeExt = ext.flatMap { $0 == "pdf" ? "txt" : $0 }
        return RichEditorView.Object.Attachment(
            type: .text,
            name: name,
            previewImage: Data(),
            imageRepresentation: Data(),
            textRepresentation: prepared.textRepresentation,
            storageSuffix: UUID().uuidString + (safeExt.map { ".\($0)" } ?? ".txt"),
            isTruncated: prepared.isTruncated,
            totalLines: prepared.isTruncated ? prepared.totalLines : nil,
            totalCharacters: prepared.isTruncated ? prepared.totalCharacters : nil,
            originalByteCount: prepared.isTruncated ? prepared.originalByteCount : nil,
            stagedFileName: prepared.stagedFileName,
        )
    }

    private static func decodePlainText(from data: Data) -> String? {
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
            return String(data: data, encoding: .utf16)
        }
        guard !data.contains(0) else { return nil }
        if data.starts(with: [0xEF, 0xBB, 0xBF]) {
            return String(data: data.dropFirst(3), encoding: .utf8)
        }
        return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
    }
}

enum ShortcutUtilities {
    static func latestConversationTranscript() throws -> String {
        try ShortcutEnvironmentGuard.ensureBootstrapped()
        guard let latest = ConversationManager.shared.usableConversations.first else {
            throw ShortcutUtilitiesError.conversationNotFound
        }
        return try conversationTranscript(for: latest)
    }

    static func conversationTranscript(for conversation: Conversation) throws -> String {
        try ShortcutEnvironmentGuard.ensureBootstrapped()
        let messages = ConversationArchive.chatMessages(in: conversation.id)
        guard !messages.isEmpty else { throw ShortcutUtilitiesError.conversationHasNoMessages }
        return ConversationArchive.transcript(title: conversation.title, messages: messages)
    }

    static func latestReply(for conversation: Conversation) throws -> String {
        try ShortcutEnvironmentGuard.ensureBootstrapped()
        guard let reply = ConversationArchive.latestReply(in: ConversationArchive.chatMessages(in: conversation.id)) else {
            throw ShortcutUtilitiesError.conversationHasNoReplies
        }
        return reply
    }

    /// Reads the full transcript of `conversation`, awaiting its `.fdconv` file on the 6.0 data-area path (step 3,
    /// commit 4; Ato 5757 L3) and falling back to the database on 5.x or pre-6.0 conversations.
    static func conversationTranscriptAsync(for conversation: Conversation) async throws -> String {
        try ShortcutEnvironmentGuard.ensureBootstrapped()
        if let messages = try await dataAreaMessagesIfNeeded(for: conversation.id) {
            let chatMessages = messages.filter { ConversationArchive.chatRoles.contains($0.role) }
            guard !chatMessages.isEmpty else { throw ShortcutUtilitiesError.conversationHasNoMessages }
            return ConversationArchive.transcript(title: conversation.title, messages: chatMessages)
        }
        return try conversationTranscript(for: conversation)
    }

    /// Reads the latest assistant reply of `conversation`, awaiting its `.fdconv` file on the 6.0 data-area path
    /// (step 3, commit 4; Ato 5757 L3) and falling back to the database on 5.x or pre-6.0 conversations.
    static func latestReplyAsync(for conversation: Conversation) async throws -> String {
        try ShortcutEnvironmentGuard.ensureBootstrapped()
        if let messages = try await dataAreaMessagesIfNeeded(for: conversation.id) {
            guard let reply = ConversationArchive.latestReply(in: messages) else {
                throw ShortcutUtilitiesError.conversationHasNoReplies
            }
            return reply
        }
        return try latestReply(for: conversation)
    }

    private static func dataAreaMessagesIfNeeded(for conversationID: Conversation.ID) async throws -> [Message]? {
        let session: ConversationSession? = await MainActor.run {
            let knownInDataArea = ConversationManager.shared.files.known(conversationID) == .described
            let hasEngine = ConversationSessionManager.shared.cachedSession(for: conversationID)?.engine != nil
            guard knownInDataArea || hasEngine else { return nil }
            return ConversationSessionManager.shared.session(for: conversationID)
        }
        guard let session else { return nil }
        await session.waitUntilOpen()
        return try await MainActor.run { () throws -> [Message]? in
            guard let engine = session.engine else { return nil }
            if let openFailure = engine.openFailureError(domain: "ShortcutUtilities") {
                throw openFailure
            }
            // Copies: the caller reads them off the main thread, where a reply may be changing the live rows.
            return session.conversationMessages.map(FDConvDisplayRows.snapshot(of:))
        }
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
