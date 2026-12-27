import Foundation
import ImageIO
import Storage
import UIKit
import UniformTypeIdentifiers

/// Context supplied by message rows so single-attachment tiles and read-only file chips can build
/// `MenuHost` context menus, VoiceOver actions, and drag items without reaching back into session storage.
@MainActor
struct MessageAttachmentMenuContext {
    var messageID: Message.ID
    var conversationID: Conversation.ID
    var isFailedMigrationReadOnly: Bool
    /// Without it the menu does not offer it.
    var onAddToInput: (@MainActor (AttachmentsBar.Item) -> Void)?
    var findFile: (@MainActor (AttachmentsBar.Item) async -> FDConvSession.LateAttachment)?
    var resolveConversationFile: (@MainActor (AttachmentsBar.Item) async -> FDConvSession.ConversationFileResolution)? = nil
    var viewControllerProvider: @MainActor () -> UIViewController?

    /// Gives `body` the attachment with its file. One the rows show without its file is looked for first; while that is in
    /// iCloud, the user is told so and nothing opens: an empty page would look like an empty file.
    @MainActor
    func withFile(of item: AttachmentsBar.Item, _ body: @escaping @MainActor (AttachmentsBar.Item) -> Void) {
        let hasFile = item.type == .text ? !item.textRepresentation.isEmpty : !item.imageRepresentation.isEmpty
        guard !hasFile, let findFile else { return body(item) }
        Task { @MainActor in
            switch await findFile(item) {
            case let .here(found): body(found ?? item)
            case .inICloud:
                viewControllerProvider()?.presentSimpleAlert(
                    title: "Downloading Conversation", message: "This conversation is downloading from iCloud. Please try again shortly.",
                )
            }
        }
    }

    func hasSameScope(as other: MessageAttachmentMenuContext?) -> Bool {
        guard let other else { return false }
        return messageID == other.messageID
            && conversationID == other.conversationID
            && isFailedMigrationReadOnly == other.isFailedMigrationReadOnly
    }
}

extension MenuFacts {
    @MainActor
    static func forMessages(isFailedMigrationReadOnly: Bool) -> MenuFacts {
        let rewriteChoices = RewriteAction.allCases.map { action in
            MenuChoice(
                id: action.rawValue,
                title: action.title,
                symbol: action.symbolName,
            )
        }
        return MenuFacts(
            isFailedMigrationReadOnly: isFailedMigrationReadOnly,
            rewriteChoices: rewriteChoices,
        )
    }
}

/// Single action executor for message rows, tool attachment rows, single attachment tiles/chips,
/// and trace search source rows.
@MainActor
enum MessageMenuExecutor {
    static func isSessionReadOnly(_ session: ConversationSession?) -> Bool {
        guard let session else { return false }
        return session.isReadOnlyMigrationFallback || MenuConversationRef.isFailedMigrationReadOnlyCheck(session.id)
    }

    /// Returns the latest retryable message identifier in `session`, returning nil when the session is
    /// read-only, currently executing, missing a chat model, or contains no retryable user turn.
    static func latestRetryableMessageID(in session: ConversationSession?) -> Message.ID? {
        guard let session,
              !isSessionReadOnly(session),
              session.currentTask == nil,
              !ConversationSessionManager.shared.isSessionExecuting(session.id),
              let modelID = session.models.chat,
              !modelID.isEmpty
        else { return nil }
        for message in session.messages.reversed() {
            guard message.role == .user || message.role == .assistant,
                  !session.isAttachmentHolder(message)
            else { continue }
            if session.nearestUserMessage(beforeOrEqual: message.objectId) != nil {
                return message.objectId
            }
        }
        return nil
    }

    @discardableResult
    static func retryLatestMessage(in session: ConversationSession?) -> Bool {
        guard let session, let targetID = latestRetryableMessageID(in: session) else {
            return false
        }
        session.retry(byClearAfter: targetID)
        return true
    }

    static func entryMessageID(_ entry: MessageListView.Entry) -> Message.ID? {
        switch entry {
        case let .userContent(id, _, _), let .aiContent(id, _, _), let .error(id, _, _):
            return id
        default:
            return nil
        }
    }

    /// Counts visible chat message entries strictly after `messageID` so "Delete w/ After"
    /// displays the exact user-visible deletion count (`1 + followingMessageCount`).
    /// Falls back to `session.messages` tail count when `entries` has not been populated.
    static func followingMessageCount(
        for messageID: Message.ID,
        in entries: [MessageListView.Entry],
        session: ConversationSession?,
    ) -> Int {
        if let index = entries.firstIndex(where: { entryMessageID($0) == messageID }) {
            return entries[(index + 1)...].count { entryMessageID($0) != nil }
        }
        guard let session,
              let position = session.messages.firstIndex(where: { $0.objectId == messageID })
        else { return 0 }
        return session.messages[(position + 1)...].count { message in
            (message.role == .user || message.role == .assistant) && !session.isAttachmentHolder(message)
        }
    }

    static func subjectAndFacts(
        for entry: MessageListView.Entry,
        in listView: MessageListView,
    ) -> (subject: MenuSubject, facts: MenuFacts, place: MenuPlace)? {
        let session = listView.session
        let isReadOnly = isSessionReadOnly(session)
        let conversationID = session?.id ?? ""

        switch entry {
        case let .userContent(id, rep, attachments):
            let hasText = !rep.content.isEmpty
            let canRetry = session?.nearestUserMessage(beforeOrEqual: id) != nil
            let canRedoEdit = listView.findRichEditor() != nil
            let following = followingMessageCount(for: id, in: listView.entries, session: session)
            let imageCount = attachments.items.count(where: Self.isRenderableImage)
            let ref = MenuMessageRef(
                id: id,
                conversationID: conversationID,
                role: .user,
                hasText: hasText,
                hasAttachments: !attachments.items.isEmpty,
                imageCount: imageCount,
                isFailedMigrationReadOnly: isReadOnly,
                canRetry: canRetry,
                canRedoEdit: canRedoEdit,
                canRewrite: hasText,
                canEdit: hasText,
                canShare: hasText,
                canCopyAsImage: true,
                followingMessageCount: following,
            )
            return (
                .message(ref),
                MenuFacts.forMessages(isFailedMigrationReadOnly: isReadOnly),
                MenuPlace(screen: .messageRow),
            )

        case let .aiContent(id, rep, attachments):
            let hasText = !rep.content.isEmpty
            let canRetry = session?.nearestUserMessage(beforeOrEqual: id) != nil
            let following = followingMessageCount(for: id, in: listView.entries, session: session)
            let imageCount = attachments.items.count(where: Self.isRenderableImage)
            let ref = MenuMessageRef(
                id: id,
                conversationID: conversationID,
                role: .assistant,
                hasText: hasText,
                hasAttachments: !attachments.items.isEmpty,
                imageCount: imageCount,
                isFailedMigrationReadOnly: isReadOnly,
                canRetry: canRetry,
                canRedoEdit: false,
                canRewrite: hasText,
                canEdit: hasText,
                canShare: hasText,
                canCopyAsImage: true,
                followingMessageCount: following,
            )
            return (
                .message(ref),
                MenuFacts.forMessages(isFailedMigrationReadOnly: isReadOnly),
                MenuPlace(screen: .messageRow),
            )

        case let .error(id, rep, _):
            let hasText = !rep.content.isEmpty
            let canRetry = session?.nearestUserMessage(beforeOrEqual: id) != nil
            let following = followingMessageCount(for: id, in: listView.entries, session: session)
            let ref = MenuMessageRef(
                id: id,
                conversationID: conversationID,
                role: .error,
                hasText: hasText,
                hasAttachments: false,
                imageCount: 0,
                isFailedMigrationReadOnly: isReadOnly,
                canRetry: canRetry,
                canRedoEdit: false,
                canRewrite: false,
                canEdit: false,
                canShare: hasText,
                canCopyAsImage: true,
                followingMessageCount: following,
            )
            return (
                .message(ref),
                MenuFacts.forMessages(isFailedMigrationReadOnly: isReadOnly),
                MenuPlace(screen: .messageRow),
            )

        case let .toolAttachments(id, attachments):
            let imageCount = attachments.items.count(where: Self.isRenderableImage)
            return (
                .toolAttachments(messageID: id, conversationID: conversationID, imageCount: imageCount),
                MenuFacts(isFailedMigrationReadOnly: isReadOnly),
                MenuPlace(screen: .toolAttachmentsRow),
            )

        case .hint, .previousVersions, .activity, .activityReporting:
            return nil
        }
    }

    static func perform(
        _ item: MenuPlanItem,
        subject: MenuSubject,
        in listView: MessageListView,
    ) {
        switch subject {
        case let .message(ref):
            performMessageAction(item, ref: ref, in: listView)
        case let .toolAttachments(messageID, _, _):
            performToolAttachmentsAction(item, messageID: messageID, in: listView)
        default:
            break
        }
    }

    // MARK: - Message Row Actions

    /// Takes a sent message back into the composer, in place of what is there.
    private static func redoEditing(
        _ messageID: Message.ID,
        of session: ConversationSession,
        in editor: RichEditorView,
        presenter: (@MainActor () -> UIViewController?)? = nil,
    ) {
        guard !isSessionReadOnly(session), let message = session.message(for: messageID) else { return }
        let rawAttachments = session.attachments(for: messageID).compactMap(\.editorAttachment)
        let hasTruncated = rawAttachments.contains { $0.type == .text && $0.isTruncated }
        if hasTruncated {
            let composerID = editor.storage.id
            Task { @MainActor [weak editor] in
                var resolvedStaged: [RichEditorView.Object.Attachment.ID: String?] = [:]
                var hasUndownloaded = false
                for item in rawAttachments where item.type == .text && item.isTruncated {
                    let resolution: FDConvSession.ConversationFileResolution = if let engine = session.engine {
                        await engine.resolveConversationFile(for: item)
                    } else {
                        .missing
                    }
                    switch resolution {
                    case let .available(url):
                        let staged = await Task.detached(priority: .userInitiated) {
                            try? LargeTextAttachmentStaging.stageCopy(of: url, preferredName: item.name)
                        }.value
                        resolvedStaged[item.id] = staged
                    case .notDownloaded:
                        hasUndownloaded = true
                    case .missing:
                        let staged = await Task.detached(priority: .userInitiated) { () -> String? in
                            guard let existing = LargeTextAttachmentStaging.existingFileURL(for: item.stagedFileName) else { return nil }
                            return try? LargeTextAttachmentStaging.stageCopy(of: existing, preferredName: item.name)
                        }.value
                        resolvedStaged[item.id] = staged
                    }
                }
                let cleanupStaged = {
                    LargeTextAttachmentStaging.removeIfUnreferenced(resolvedStaged.values.compactMap { $0 })
                }
                guard !hasUndownloaded else {
                    cleanupStaged()
                    (presenter?() ?? editor?.parentViewController)?.presentSimpleAlert(
                        title: "Downloading Conversation",
                        message: "This conversation is downloading from iCloud. Please try again shortly.",
                    )
                    return
                }
                guard let editor, editor.storage.id == composerID,
                      !isSessionReadOnly(session),
                      session.message(for: messageID) != nil
                else {
                    cleanupStaged()
                    return
                }
                finishRedoEditing(
                    messageID: messageID,
                    message: message,
                    rawAttachments: rawAttachments,
                    resolvedStaged: resolvedStaged,
                    of: session,
                    in: editor,
                )
            }
            return
        }
        finishRedoEditing(
            messageID: messageID,
            message: message,
            rawAttachments: rawAttachments,
            resolvedStaged: [:],
            of: session,
            in: editor,
        )
    }

    private static func finishRedoEditing(
        messageID: Message.ID,
        message: Message,
        rawAttachments: [RichEditorView.Object.Attachment],
        resolvedStaged: [RichEditorView.Object.Attachment.ID: String?],
        of session: ConversationSession,
        in editor: RichEditorView,
    ) {
        guard !isSessionReadOnly(session) else { return }
        let attachments = rawAttachments.map { item -> RichEditorView.Object.Attachment in
            if item.type == .text, item.isTruncated {
                let stagedName = resolvedStaged[item.id] ?? nil
                let preservedConversationFile: String? = stagedName != nil ? item.conversationFile : nil
                return RichEditorView.Object.Attachment(
                    type: .text,
                    name: item.name,
                    previewImage: item.previewImage,
                    imageRepresentation: Data(),
                    textRepresentation: item.textRepresentation,
                    storageSuffix: item.storageSuffix,
                    isTruncated: true,
                    totalLines: item.totalLines,
                    totalCharacters: item.totalCharacters,
                    originalByteCount: item.originalByteCount,
                    stagedFileName: stagedName,
                    conversationFile: preservedConversationFile,
                )
            }
            return RichEditorView.Object.Attachment(
                type: item.type,
                name: item.name,
                previewImage: item.previewImage,
                imageRepresentation: item.imageRepresentation,
                textRepresentation: item.textRepresentation,
                storageSuffix: item.storageSuffix,
            )
        }
        // A send that waits for those photos was for the draft that goes now.
        ShortcutPendingSendCoordinator.shared.consumePendingSend(for: session.id)
        editor.cancelLoadingPhotos()
        editor.refill(withText: message.document, attachments: attachments)
        session.noteResending(messageID)
        session.deleteCurrentAndAfter(messageIdentifier: messageID)
        if attachments.contains(where: \.hasReadableFullTextOriginal) {
            editor.scheduleLargeTextToolAlertIfNeeded()
        }
        Task { @MainActor in editor.focus() }
    }

    private static func performMessageAction(
        _ item: MenuPlanItem,
        ref: MenuMessageRef,
        in listView: MessageListView,
    ) {
        let session = listView.session
        let entryID = entryID(for: ref)
        let referenceView = listView.resolvedReferenceView(for: ref.id, entryID: entryID)
        let content = messageText(for: ref.id, in: listView)

        switch item.action {
        case .retryMessage:
            guard let session, !isSessionReadOnly(session) else { return }
            session.retry(byClearAfter: ref.id)

        case .redoEditMessage:
            guard let session,
                  !isSessionReadOnly(session),
                  session.message(for: ref.id) != nil,
                  let editor = listView.findRichEditor()
            else { return }
            let presenter: @MainActor () -> UIViewController? = { [weak listView] in listView?.parentViewController }
            guard editor.hasUnsentContent else { return redoEditing(ref.id, of: session, in: editor, presenter: presenter) }
            let composer = editor.storage.id
            listView.messageMenuHost.presentConfirmation(
                MenuConfirmation(
                    title: String(localized: "Replace Your Draft?"),
                    message: String(localized: "The text and attachments you haven't sent will be removed."),
                    confirmTitle: String(localized: "Replace"),
                ),
            ) { [weak editor] in
                // A link or a Shortcut may have opened another conversation behind the question.
                guard let editor, editor.storage.id == composer else { return }
                redoEditing(ref.id, of: session, in: editor, presenter: presenter)
            }

        case .copyMessage:
            guard !content.isEmpty else { return }
            UIPasteboard.general.string = content
            Indicator.present(title: "Copied", preset: .done, referencingView: listView)

        case .viewRawMessage:
            guard !content.isEmpty else { return }
            listView.presentAndReturnDetailCodeController(
                code: NSAttributedString(string: content),
                language: "markdown",
                title: String(localized: "Raw Content"),
            )

        case .copyAsImage:
            guard let rowView = referenceView else { return }
            UIPasteboard.general.image = MessageListView.image(ofRow: rowView)
            Indicator.present(title: "Copied", preset: .done, referencingView: listView)

        case .shareMessage:
            guard !content.isEmpty else { return }
            DisposableExporter(data: Data(content.utf8), pathExtension: "txt")
                .run(anchor: referenceView ?? listView, mode: .text)

        case .rewriteMessage:
            guard let session,
                  !isSessionReadOnly(session),
                  let rawValue = item.payloadID,
                  let rewrite = RewriteAction(rawValue: rawValue)
            else { return }
            rewrite.send(to: session, message: ref.id, bindView: listView)

        case .editMessage:
            guard let session, !isSessionReadOnly(session), !content.isEmpty else { return }
            let viewer = listView.presentAndReturnDetailCodeController(
                code: NSAttributedString(string: content),
                language: "markdown",
                title: String(localized: "Edit"),
            )
            guard let editorController = viewer as? CodeEditorController else {
                assertionFailure()
                return
            }
            let messageID = ref.id
            editorController.collectEditedContent { [weak listView] text in
                guard let currentSession = listView?.session, !Self.isSessionReadOnly(currentSession) else { return }
                Logger.ui.infoFile("edited \(messageID): \(text.count) characters")
                currentSession.update(messageIdentifier: messageID, content: text)
            }

        case .deleteMessage:
            guard let session, !isSessionReadOnly(session) else { return }
            session.delete(messageIdentifier: ref.id)

        case .deleteMessageAndAfter:
            guard let session, !isSessionReadOnly(session) else { return }
            session.deleteCurrentAndAfter(messageIdentifier: ref.id)

        default:
            break
        }
    }

    // MARK: - Tool Attachments Row Actions

    private static func performToolAttachmentsAction(
        _ item: MenuPlanItem,
        messageID: Message.ID,
        in listView: MessageListView,
    ) {
        let entryID = "ToolAttachments.\(messageID)"
        let referenceView = listView.resolvedReferenceView(for: messageID, entryID: entryID)
        let attachments = toolAttachmentItems(for: messageID, in: listView)

        switch item.action {
        case .copyAsImage:
            guard let rowView = referenceView else { return }
            UIPasteboard.general.image = MessageListView.image(ofRow: rowView)
            Indicator.present(title: "Copied", preset: .done, referencingView: listView)

        case .saveAllImages:
            let files = attachments.filter(Self.isRenderableImage).compactMap(Self.exportFile(for:))
            DisposableExporter.make(files: files, title: "Save All Images")?
                .run(anchor: referenceView ?? listView, mode: .file)

        case .shareAttachment:
            let files = attachments.compactMap(Self.exportFile(for:))
            DisposableExporter.make(files: files, title: "Share")?
                .run(anchor: referenceView ?? listView, mode: .text)

        default:
            break
        }
    }

    // MARK: - Single Attachment Actions

    static func performAttachmentAction(
        _ item: MenuPlanItem,
        attachment: AttachmentsBar.Item,
        context: MessageAttachmentMenuContext,
        anchorView: UIView?,
        onPreview: @escaping @MainActor (AttachmentsBar.Item) -> Void,
    ) {
        context.withFile(of: attachment) { perform(item, attachment: $0, context: context, anchorView: anchorView, onPreview: onPreview) }
    }

    private static func perform(
        _ item: MenuPlanItem,
        attachment: AttachmentsBar.Item,
        context: MessageAttachmentMenuContext,
        anchorView: UIView?,
        onPreview: @escaping @MainActor (AttachmentsBar.Item) -> Void,
    ) {
        switch item.action {
        case .quickLookAttachment:
            onPreview(attachment)

        case .copyAttachmentImage:
            let image = (!attachment.imageRepresentation.isEmpty ? UIImage(data: attachment.imageRepresentation) : nil)
                ?? UIImage(data: attachment.previewImage)
            guard let image else { return }
            UIPasteboard.general.image = image
            Indicator.present(title: "Copied", preset: .done, referencingView: anchorView)

        case .shareAttachment:
            guard let anchor = anchorView ?? context.viewControllerProvider()?.view else { return }
            if attachment.type == .text, attachment.isTruncated, let resolve = context.resolveConversationFile {
                Task { @MainActor [weak anchor] in
                    guard let anchor else { return }
                    switch await resolve(attachment) {
                    case let .available(url):
                        Self.shareExporter(for: attachment, fullFileURL: url)?.run(anchor: anchor, mode: .text)
                    case .notDownloaded:
                        context.viewControllerProvider()?.presentSimpleAlert(
                            title: "Downloading Conversation",
                            message: "This conversation is downloading from iCloud. Please try again shortly.",
                        )
                    case .missing:
                        let fallback = LargeTextAttachmentStaging.existingFileURL(for: attachment.stagedFileName)
                        Self.shareExporter(for: attachment, fullFileURL: fallback)?.run(anchor: anchor, mode: .text)
                    }
                }
                return
            }
            Self.shareExporter(for: attachment, fullFileURL: LargeTextAttachmentStaging.existingFileURL(for: attachment.stagedFileName))?
                .run(anchor: anchor, mode: .text)

        case .exportAttachment:
            guard let anchor = anchorView ?? context.viewControllerProvider()?.view else { return }
            if attachment.type == .text, attachment.isTruncated, let resolve = context.resolveConversationFile {
                Task { @MainActor [weak anchor] in
                    guard let anchor else { return }
                    switch await resolve(attachment) {
                    case let .available(url):
                        Self.exporter(for: attachment, fullFileURL: url)?.run(anchor: anchor, mode: .file)
                    case .notDownloaded:
                        context.viewControllerProvider()?.presentSimpleAlert(
                            title: "Downloading Conversation",
                            message: "This conversation is downloading from iCloud. Please try again shortly.",
                        )
                    case .missing:
                        let fallback = LargeTextAttachmentStaging.existingFileURL(for: attachment.stagedFileName)
                        Self.exporter(for: attachment, fullFileURL: fallback)?.run(anchor: anchor, mode: .file)
                    }
                }
                return
            }
            exporter(for: attachment, fullFileURL: LargeTextAttachmentStaging.existingFileURL(for: attachment.stagedFileName))?
                .run(anchor: anchor, mode: .file)

        case .addAttachmentToInput:
            guard !context.isFailedMigrationReadOnly else { return }
            context.onAddToInput?(attachment)

        default:
            break
        }
    }

    /// Saves the file where the user picks, and nowhere else: no copy in Exports.
    static func exporter(for attachment: AttachmentsBar.Item, fullFileURL: URL? = nil) -> DisposableExporter? {
        if attachment.type == .text, attachment.isTruncated, let fullFileURL,
           let streaming = DisposableExporter.make(
               copyingFileAt: fullFileURL,
               displayName: attachment.name,
               title: "Export Document",
               keepsPublicCopy: false,
           )
        {
            return streaming
        }
        return exportFile(for: attachment).flatMap { DisposableExporter.make(files: [$0], title: "Export Document", keepsPublicCopy: false) }
    }

    static func shareExporter(for attachment: AttachmentsBar.Item, fullFileURL: URL? = nil) -> DisposableExporter? {
        if attachment.type == .text, attachment.isTruncated, let fullFileURL,
           let streaming = DisposableExporter.make(
               copyingFileAt: fullFileURL,
               displayName: attachment.name,
               title: "Share",
           )
        {
            return streaming
        }
        return exportFile(for: attachment).flatMap { DisposableExporter.make(files: [$0], title: "Share") }
    }

    // MARK: - Trace Search Source Actions

    static func performTraceSourceAction(
        _ item: MenuPlanItem,
        ref: MenuTraceSourceRef,
        anchorView: UIView?,
    ) {
        guard let url = URL(string: ref.urlString) else { return }
        switch item.action {
        case .viewTraceSource:
            guard url.isWebLink else { return }
            Indicator.present(url, referencedView: anchorView)

        case .shareTraceSource:
            guard let anchor = anchorView else { return }
            DisposableExporter(data: Data(ref.urlString.utf8), pathExtension: "txt")
                .run(anchor: anchor, mode: .text)

        case .openTraceSourceInBrowser:
            guard url.isWebLink else { return }
            UIApplication.shared.open(url)

        default:
            break
        }
    }

    // MARK: - Helpers

    static func isRenderableImage(_ item: AttachmentsBar.Item) -> Bool {
        item.type == .image && (!item.imageRepresentation.isEmpty || !item.previewImage.isEmpty)
    }

    static func exportFile(for item: AttachmentsBar.Item) -> (data: Data, name: String, pathExtension: String)? {
        switch item.type {
        case .image:
            let data = item.imageRepresentation.isEmpty ? item.previewImage : item.imageRepresentation
            guard !data.isEmpty else { return nil }
            let ext = detectedImageExtension(for: data, storageSuffix: item.storageSuffix)
            let name = item.name.trimmingCharacters(in: .whitespacesAndNewlines)
            return (data, name.isEmpty ? "Image" : name, ext)

        case .audio:
            guard !item.imageRepresentation.isEmpty else { return nil }
            let suffixExt = URL(fileURLWithPath: item.storageSuffix).pathExtension
            let ext = suffixExt.isEmpty ? "m4a" : suffixExt
            let name = item.name.trimmingCharacters(in: .whitespacesAndNewlines)
            return (item.imageRepresentation, name.isEmpty ? "Audio" : name, ext)

        case .text:
            let data = Data(item.textRepresentation.utf8)
            let rawNameExt = (item.name as NSString).pathExtension
            let ext: String
            if rawNameExt.isEmpty, item.storageSuffix.isEmpty {
                // A file the model wrote (no suffix of its own) keeps its name, such as Makefile.
                ext = ""
            } else {
                ext = RichEditorView.Object.Attachment.validatedStorageExtension(from: item.name)
                    ?? RichEditorView.Object.Attachment.sanitizedStorageExtension(from: item.storageSuffix, fallback: "txt")
            }
            let name = item.name.trimmingCharacters(in: .whitespacesAndNewlines)
            return (data, name.isEmpty ? "Attachment" : name, ext)
        }
    }

    private static func detectedImageExtension(for data: Data, storageSuffix: String) -> String {
        if let source = CGImageSourceCreateWithData(data as CFData, nil),
           let typeID = CGImageSourceGetType(source) as String?,
           let type = UTType(typeID),
           let preferred = type.preferredFilenameExtension
        {
            return preferred
        }
        let suffixExt = URL(fileURLWithPath: storageSuffix).pathExtension
        return suffixExt.isEmpty ? "png" : suffixExt
    }

    private static func entryID(for ref: MenuMessageRef) -> String {
        switch ref.role {
        case .user: "UserContent.\(ref.id)"
        case .assistant: "AiContent.\(ref.id)"
        case .error: "Error.\(ref.id)"
        case .tool: "ToolAttachments.\(ref.id)"
        case .hint: "Hint.\(ref.id)"
        }
    }

    private static func messageText(for messageID: Message.ID, in listView: MessageListView) -> String {
        for entry in listView.entries {
            switch entry {
            case let .userContent(id, rep, _) where id == messageID:
                return rep.content
            case let .aiContent(id, rep, _) where id == messageID:
                return rep.content
            case let .error(id, rep, _) where id == messageID:
                return rep.content
            default:
                continue
            }
        }
        return listView.session?.message(for: messageID)?.document.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private static func toolAttachmentItems(for messageID: Message.ID, in listView: MessageListView) -> [AttachmentsBar.Item] {
        for entry in listView.entries {
            if case let .toolAttachments(id, attachments) = entry, id == messageID {
                return attachments.items
            }
        }
        return listView.session?.attachments(for: messageID).compactMap(\.editorAttachment) ?? []
    }
}

// MARK: - Single Attachment Tile Interaction (Context Menu + Drag + VoiceOver)

/// Owns the `UIContextMenuInteractionDelegate`, `UIDragInteractionDelegate`, and `MenuHost`
/// for one image tile inside `MessageImageGrid`.
@MainActor
final class MessageAttachmentTileInteraction: NSObject, UIContextMenuInteractionDelegate, UIDragInteractionDelegate {
    weak var tileView: UIView?
    let item: AttachmentsBar.Item
    var context: MessageAttachmentMenuContext
    private let onPreview: @MainActor (AttachmentsBar.Item) -> Void
    private weak var contextMenuInteractionRef: UIContextMenuInteraction?
    private weak var dragInteractionRef: UIDragInteraction?

    private(set) lazy var menuHost: MenuHost = MenuHost(
        viewControllerProvider: { [weak self] in self?.context.viewControllerProvider() },
        place: MenuPlace(screen: .messageAttachmentTile),
        performer: { [weak self] planItem, _ in
            guard let self else { return }
            MessageMenuExecutor.performAttachmentAction(
                planItem,
                attachment: item,
                context: context,
                anchorView: tileView,
                onPreview: onPreview,
            )
        },
    )

    init(
        tileView: UIView,
        item: AttachmentsBar.Item,
        context: MessageAttachmentMenuContext,
        onPreview: @escaping @MainActor (AttachmentsBar.Item) -> Void,
    ) {
        self.tileView = tileView
        self.item = item
        self.context = context
        self.onPreview = onPreview
        super.init()
    }

    var attachmentRef: MenuAttachmentRef {
        var ref = MenuAttachmentRef(
            id: item.id.uuidString,
            messageID: context.messageID,
            conversationID: context.conversationID,
            kind: .image,
            fileName: item.name,
            isFailedMigrationReadOnly: context.isFailedMigrationReadOnly,
        )
        ref.canAddToInput = context.onAddToInput != nil
        return ref
    }

    func attach(to tile: UIButton) {
        tileView = tile
        let menuInteraction = UIContextMenuInteraction(delegate: self)
        tile.addInteraction(menuInteraction)
        contextMenuInteractionRef = menuInteraction

        let dragInteraction = UIDragInteraction(delegate: self)
        dragInteraction.isEnabled = true
        tile.addInteraction(dragInteraction)
        dragInteractionRef = dragInteraction

        tile.accessibilityCustomActions = menuHost.accessibilityCustomActions(
            for: .messageAttachment(attachmentRef),
            facts: MenuFacts(isFailedMigrationReadOnly: context.isFailedMigrationReadOnly),
            excludingPrimary: .quickLookAttachment,
        )
    }

    func detach(from tile: UIButton) {
        if let menuInteraction = contextMenuInteractionRef {
            tile.removeInteraction(menuInteraction)
        }
        if let dragInteraction = dragInteractionRef {
            tile.removeInteraction(dragInteraction)
        }
        tile.accessibilityCustomActions = nil
    }

    // MARK: UIContextMenuInteractionDelegate

    func contextMenuInteraction(
        _: UIContextMenuInteraction,
        configurationForMenuAtLocation _: CGPoint,
    ) -> UIContextMenuConfiguration? {
        let ref = attachmentRef
        let isReadOnly = context.isFailedMigrationReadOnly
        return menuHost.contextMenuConfiguration(
            for: .messageAttachment(ref),
            id: MenuItemID.attachment(item.id.uuidString),
            facts: { MenuFacts(isFailedMigrationReadOnly: isReadOnly) },
        )
    }

    func contextMenuInteraction(
        _: UIContextMenuInteraction,
        configuration _: UIContextMenuConfiguration,
        highlightPreviewForItemWithIdentifier _: any NSCopying,
    ) -> UITargetedPreview? {
        #if targetEnvironment(macCatalyst)
            return nil
        #else
            let radius = MessageImageGrid.cornerRadius(for: tileView?.bounds.size ?? .zero)
            return MenuPreview.targetedPreview(for: tileView, cornerRadius: radius, backgroundColor: .clear)
        #endif
    }

    func contextMenuInteraction(
        _: UIContextMenuInteraction,
        configuration _: UIContextMenuConfiguration,
        dismissalPreviewForItemWithIdentifier _: any NSCopying,
    ) -> UITargetedPreview? {
        #if targetEnvironment(macCatalyst)
            return nil
        #else
            let radius = MessageImageGrid.cornerRadius(for: tileView?.bounds.size ?? .zero)
            return MenuPreview.targetedPreview(for: tileView, cornerRadius: radius, backgroundColor: .clear)
        #endif
    }

    // MARK: UIDragInteractionDelegate

    func dragInteraction(_: UIDragInteraction, itemsForBeginning _: any UIDragSession) -> [UIDragItem] {
        [MenuHost.dragItem(for: item, conversationID: context.conversationID, messageID: context.messageID)]
    }
}

// MARK: - Read-Only File Chip Bar Menu Coordinator

/// Wires `MessageAttachmentsView.filesBar` (`isDeletable == false`) to `MenuHost` so file chips
/// receive Quick Look, Share, Add to Input (when writable), safe previews, and VoiceOver actions.
@MainActor
final class MessageAttachmentsFileBarMenuCoordinator {
    private weak var bar: AttachmentsBar?
    private var context: MessageAttachmentMenuContext?
    private var onPreview: (@MainActor (AttachmentsBar.Item) -> Void)?
    private var menuHost: MenuHost?

    func updateContext(
        _ context: MessageAttachmentMenuContext,
        onPreview: @escaping @MainActor (AttachmentsBar.Item) -> Void,
    ) {
        self.context = context
        self.onPreview = onPreview
    }

    private static func ref(for item: AttachmentsBar.Item, in context: MessageAttachmentMenuContext) -> MenuAttachmentRef {
        var ref = MenuAttachmentRef(
            id: item.id.uuidString,
            messageID: context.messageID,
            conversationID: context.conversationID,
            kind: item.type == .image ? .image : .file,
            fileName: item.name,
            isFailedMigrationReadOnly: context.isFailedMigrationReadOnly,
        )
        ref.canAddToInput = context.onAddToInput != nil
        #if targetEnvironment(macCatalyst)
            // The share sheet of an iPhone or iPad saves a file elsewhere (Save to Files); a Mac's does not.
            ref.canExport = item.type == .text
        #endif
        return ref
    }

    func configure(
        bar: AttachmentsBar,
        context: MessageAttachmentMenuContext?,
        onPreview: @escaping @MainActor (AttachmentsBar.Item) -> Void,
    ) {
        if let context,
           self.bar === bar,
           menuHost != nil,
           self.context?.hasSameScope(as: context) == true
        {
            updateContext(context, onPreview: onPreview)
            return
        }

        self.bar = bar
        self.context = context

        guard context != nil else {
            self.onPreview = nil
            menuHost = nil
            bar.contextMenuConfigurationProvider = nil
            bar.accessibilityCustomActionsProvider = nil
            bar.previewForContextMenuProvider = nil
            return
        }

        self.onPreview = onPreview

        let host = MenuHost(
            viewControllerProvider: { [weak self] in self?.context?.viewControllerProvider() },
            place: MenuPlace(screen: .messageAttachmentTile),
            performer: { [weak self, weak bar] planItem, subject in
                guard case let .messageAttachment(ref) = subject,
                      let self,
                      let context = self.context,
                      let bar,
                      let uuid = UUID(uuidString: ref.id),
                      let attachment = bar.attachments[uuid]
                else { return }
                let cellView = bar.indexPath(for: uuid).flatMap { bar.collectionView.cellForItem(at: $0) }
                MessageMenuExecutor.performAttachmentAction(
                    planItem,
                    attachment: attachment,
                    context: context,
                    anchorView: cellView ?? bar,
                    onPreview: { [weak self] item in
                        self?.onPreview?(item)
                    },
                )
            },
        )
        menuHost = host

        bar.contextMenuConfigurationProvider = { [weak self, weak host] item, _ in
            guard let self, let host, let context = self.context else { return nil }
            let ref = Self.ref(for: item, in: context)
            return host.contextMenuConfiguration(
                for: .messageAttachment(ref),
                id: MenuItemID.attachment(item.id.uuidString),
                facts: { MenuFacts(isFailedMigrationReadOnly: context.isFailedMigrationReadOnly) },
            )
        }

        bar.accessibilityCustomActionsProvider = { [weak self, weak host] item in
            guard let self, let host, let context = self.context else { return [] }
            let ref = Self.ref(for: item, in: context)
            return host.accessibilityCustomActions(
                for: .messageAttachment(ref),
                facts: MenuFacts(isFailedMigrationReadOnly: context.isFailedMigrationReadOnly),
                excludingPrimary: .quickLookAttachment,
            )
        }

        bar.previewForContextMenuProvider = { [weak bar] collectionView, configuration in
            #if targetEnvironment(macCatalyst)
                return nil
            #else
                return MenuPreview.targetedPreview(
                    for: configuration,
                    in: collectionView,
                    cornerRadius: AttachmentsBar.itemCornerRadius,
                    backgroundColor: .clear,
                ) { itemID in
                    guard let uuid = UUID(uuidString: itemID.payload) else { return nil }
                    return bar?.indexPath(for: uuid)
                }
            #endif
        }
    }
}

// MARK: - MenuHost Factories

extension MenuHost {
    static func makeMessageHost(for listView: MessageListView) -> MenuHost {
        MenuHost(
            viewControllerProvider: { [weak listView] in listView?.parentViewController },
            place: MenuPlace(screen: .messageRow),
            performer: { [weak listView] item, subject in
                guard let listView else { return }
                MessageMenuExecutor.perform(item, subject: subject, in: listView)
            },
        )
    }

    static func makeTraceSearchHost(
        viewController: UIViewController?,
        anchorViewProvider: @escaping @MainActor (MenuTraceSourceRef) -> UIView?,
    ) -> MenuHost {
        MenuHost(
            viewController: viewController,
            place: MenuPlace(screen: .traceSearchRow),
            performer: { item, subject in
                guard case let .traceSearchSource(ref) = subject else { return }
                MessageMenuExecutor.performTraceSourceAction(
                    item,
                    ref: ref,
                    anchorView: anchorViewProvider(ref),
                )
            },
        )
    }
}
