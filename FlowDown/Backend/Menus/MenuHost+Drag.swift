import Foundation
import ImageIO
import Storage
import UIKit
import UniformTypeIdentifiers

/// Local drag token attached to `UIDragItem.localObject` for instant in-app sidebar favorite toggles.
final class MenuLocalConversationDrag: NSObject {
    let conversationID: Conversation.ID

    init(conversationID: Conversation.ID) {
        self.conversationID = conversationID
        super.init()
    }
}

/// Local drag token attached to `UIDragItem.localObject` when dragging a message attachment
/// from `MessageImageGrid` directly into `RichEditorView` or `ChatView`.
final class MenuDraggedMessageAttachment: NSObject {
    let item: AttachmentsBar.Item
    let conversationID: Conversation.ID
    let messageID: Message.ID

    init(item: AttachmentsBar.Item, conversationID: Conversation.ID, messageID: Message.ID) {
        self.item = item
        self.conversationID = conversationID
        self.messageID = messageID
        super.init()
    }
}

extension MenuHost {
    /// Shared serial import queue used when external drops supply multiple images or files.
    static let sharedDropImportQueue = MenuSerialImportQueue()

    /// Builds lazy Markdown (`public.utf8-plain-text` + `.md`) drag items for one or more conversations.
    /// Exporting happens strictly on demand when an external drop target requests the data.
    func dragItems(for conversationIDs: [Conversation.ID]) -> [UIDragItem] {
        let markdownType = UTType(filenameExtension: "md") ?? .plainText
        return conversationIDs.map { id in
            let title = ConversationManager.shared.conversation(identifier: id)?.title
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let suggestedName = (title?.isEmpty == false ? title! : String(localized: "Conversation")).sanitizedFileName
            let provider = NSItemProvider()
            provider.suggestedName = suggestedName

            provider.registerDataRepresentation(forTypeIdentifier: markdownType.identifier, visibility: .all) { completion in
                Task { @MainActor in
                    ConversationManager.shared.exportConversation(identifier: id, exportFormat: .markdown) { result in
                        switch result {
                        case let .success(markdown):
                            completion(Data(markdown.utf8), nil)
                        case let .failure(error):
                            completion(nil, error)
                        }
                    }
                }
                return nil
            }

            if markdownType != .utf8PlainText {
                provider.registerDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier, visibility: .all) { completion in
                    Task { @MainActor in
                        ConversationManager.shared.exportConversation(identifier: id, exportFormat: .markdown) { result in
                            switch result {
                            case let .success(markdown):
                                completion(Data(markdown.utf8), nil)
                            case let .failure(error):
                                completion(nil, error)
                            }
                        }
                    }
                    return nil
                }
            }

            let dragItem = UIDragItem(itemProvider: provider)
            dragItem.localObject = MenuLocalConversationDrag(conversationID: id)
            return dragItem
        }
    }

    /// Extracts local conversation IDs carried by a sidebar drag session.
    static func localConversationIDs(in session: UIDropSession) -> [Conversation.ID] {
        guard let localItems = session.localDragSession?.items else { return [] }
        return localItems.compactMap { ($0.localObject as? MenuLocalConversationDrag)?.conversationID }
    }

    /// Classifies an incoming sidebar drop session into a pure `MenuDragPayload`.
    static func sidebarDropPayload(for session: UIDropSession) -> MenuDragPayload {
        let localIDs = localConversationIDs(in: session)
        if !localIDs.isEmpty {
            return .conversations(localIDs)
        }
        let imageCount = session.items.count { item in
            item.itemProvider.canLoadObject(ofClass: UIImage.self)
                || item.itemProvider.hasItemConformingToTypeIdentifier(UTType.image.identifier)
        }
        if imageCount > 0 {
            return .externalImages(count: imageCount)
        }
        let hasText = session.items.contains { item in
            item.itemProvider.canLoadObject(ofClass: NSString.self)
                || item.itemProvider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier)
        }
        if hasText {
            return .externalText
        }
        return .unsupported
    }

    /// Translates a pure `MenuDropProposal` to UIKit's `UITableViewDropProposal`.
    static func tableDropProposal(from proposal: MenuDropProposal) -> UITableViewDropProposal {
        switch proposal.operation {
        case .move:
            UITableViewDropProposal(operation: .move, intent: .unspecified)
        case .copy:
            UITableViewDropProposal(operation: .copy, intent: .unspecified)
        case .forbidden:
            UITableViewDropProposal(operation: .forbidden)
        case .cancel:
            UITableViewDropProposal(operation: .cancel)
        }
    }

    /// Translates a pure `MenuDropProposal` to UIKit's `UIDropProposal`.
    static func dropProposal(from proposal: MenuDropProposal) -> UIDropProposal {
        switch proposal.operation {
        case .move:
            UIDropProposal(operation: .move)
        case .copy:
            UIDropProposal(operation: .copy)
        case .forbidden:
            UIDropProposal(operation: .forbidden)
        case .cancel:
            UIDropProposal(operation: .cancel)
        }
    }

    /// Builds a drag item for a single message image tile exporting full-resolution image data
    /// for external apps (Finder, Photos, Notes, Split View) and attaching a local token for chat input drop-in.
    static func dragItem(
        for attachment: AttachmentsBar.Item,
        conversationID: Conversation.ID,
        messageID: Message.ID,
    ) -> UIDragItem {
        let rawData = attachment.imageRepresentation.isEmpty ? attachment.previewImage : attachment.imageRepresentation
        let provider = NSItemProvider()
        provider.suggestedName = suggestedAttachmentBaseName(for: attachment)

        if !rawData.isEmpty {
            let nativeType = detectedImageUTType(for: rawData, storageSuffix: attachment.storageSuffix)
            provider.registerDataRepresentation(forTypeIdentifier: nativeType.identifier, visibility: .all) { completion in
                completion(rawData, nil)
                return nil
            }
            if let image = UIImage(data: rawData) {
                provider.registerObject(image, visibility: .all)
            }
        }

        let dragItem = UIDragItem(itemProvider: provider)
        dragItem.localObject = MenuDraggedMessageAttachment(
            item: attachment,
            conversationID: conversationID,
            messageID: messageID,
        )
        return dragItem
    }

    /// Extracts local message attachment payloads carried by an in-app drag session.
    static func localDraggedAttachments(in session: UIDropSession) -> [MenuDraggedMessageAttachment] {
        guard let localItems = session.localDragSession?.items else { return [] }
        return localItems.compactMap { $0.localObject as? MenuDraggedMessageAttachment }
    }

    /// Classifies an incoming chat input / chat area drop session into a pure `MenuDragPayload`.
    static func chatInputDropPayload(for session: UIDropSession) -> MenuDragPayload {
        if session.localDragSession != nil {
            let localAttachments = localDraggedAttachments(in: session)
            guard let first = localAttachments.first else {
                return .unsupported
            }
            return .messageImage(messageID: first.messageID, attachmentID: first.item.id.uuidString)
        }

        guard !session.items.isEmpty else { return .unsupported }
        let providers = session.items.map(\.itemProvider)

        if providers.contains(where: { $0.hasItemConformingToTypeIdentifier(UTType.folder.identifier) }) {
            return .externalFolder
        }

        var fileCount = 0
        var imageCount = 0
        var hasText = false

        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                fileCount += 1
            } else if provider.canLoadObject(ofClass: UIImage.self)
                || provider.hasItemConformingToTypeIdentifier(UTType.image.identifier)
            {
                imageCount += 1
            } else if provider.canLoadObject(ofClass: NSString.self)
                || provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier)
            {
                hasText = true
            } else if provider.hasItemConformingToTypeIdentifier(UTType.item.identifier) {
                fileCount += 1
            }
        }

        if fileCount > 0 {
            return .externalFiles(count: fileCount + imageCount)
        }
        if imageCount > 0 {
            return .externalImages(count: imageCount)
        }
        if hasText {
            return .externalText
        }
        return .unsupported
    }

    private static func suggestedAttachmentBaseName(for attachment: AttachmentsBar.Item) -> String {
        let trimmed = attachment.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate = trimmed.isEmpty ? "Image" : trimmed
        let withoutExtension = URL(fileURLWithPath: candidate).deletingPathExtension().lastPathComponent
        let base = withoutExtension.isEmpty ? candidate : withoutExtension
        return base.sanitizedFileName
    }

    private static func detectedImageUTType(for data: Data, storageSuffix: String) -> UTType {
        if let source = CGImageSourceCreateWithData(data as CFData, nil),
           let typeIdentifier = CGImageSourceGetType(source) as String?,
           let detected = UTType(typeIdentifier),
           detected.conforms(to: .image)
        {
            return detected
        }
        let suffixExt = URL(fileURLWithPath: storageSuffix).pathExtension
        if !suffixExt.isEmpty,
           let fromSuffix = UTType(filenameExtension: suffixExt),
           fromSuffix.conforms(to: .image)
        {
            return fromSuffix
        }
        return .png
    }

    /// Applies a local conversation drop onto the sidebar Favorite or Date section, skipping read-only items.
    @discardableResult
    static func applySidebarConversationDrop(ids: [Conversation.ID], toFavorite: Bool) -> Int {
        var updatedCount = 0
        for id in ids {
            guard !MenuConversationRef.isFailedMigrationReadOnlyCheck(id),
                  let conv = ConversationManager.shared.conversation(identifier: id),
                  conv.isFavorite != toFavorite
            else { continue }
            ConversationManager.shared.editConversation(identifier: id) {
                $0.update(\.isFavorite, to: toFavorite)
            }
            updatedCount += 1
        }
        return updatedCount
    }

    /// Accepts external text and/or image drops onto the sidebar by creating a new conversation,
    /// pre-filling its editor draft, and selecting it.
    static func handleSidebarExternalDrop(providers: [NSItemProvider]) {
        guard !providers.isEmpty else { return }
        sharedDropImportQueue.enqueue {
            var texts: [String] = []
            var imagePayloads: [(name: String, data: Data)] = []

            for provider in providers {
                if provider.canLoadObject(ofClass: UIImage.self)
                    || provider.hasItemConformingToTypeIdentifier(UTType.image.identifier),
                    let data = await loadImageData(from: provider)
                {
                    let name = provider.suggestedName?.nilIfEmpty ?? "Image"
                    imagePayloads.append((name: name, data: data))
                } else if provider.canLoadObject(ofClass: NSString.self)
                    || provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier),
                    let text = await loadString(from: provider),
                    !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                {
                    texts.append(text)
                }
            }

            guard !texts.isEmpty || !imagePayloads.isEmpty else { return }

            let conversation = ConversationManager.shared.createNewConversation()
            let storage = TemporaryStorage(id: conversation.id)
            var attachments: [RichEditorView.Object.Attachment] = []
            for payload in imagePayloads {
                if let attachment = await RichEditorView.Object.Attachment.makeImageAttachment(
                    data: payload.data,
                    storage: storage,
                    name: payload.name,
                ) {
                    attachments.append(attachment)
                }
            }

            let joinedText = texts.joined(separator: "\n\n")
            guard !joinedText.isEmpty || !attachments.isEmpty else {
                ConversationManager.shared.deleteConversation(identifier: conversation.id)
                return
            }

            var editorObject = ConversationManager.shared.getRichEditorObject(identifier: conversation.id) ?? RichEditorView.Object()
            editorObject.text = joinedText
            editorObject.attachments.append(contentsOf: attachments)
            if editorObject.options[.storagePrefix] == nil {
                editorObject.options[.storagePrefix] = .url(storage.storageDir)
            }
            ConversationManager.shared.setRichEditorObject(identifier: conversation.id, editorObject)
            ChatSelection.shared.select(conversation.id, options: [.collapseSidebar, .focusEditor])
            NotificationCenter.default.post(name: NSNotification.Name("RefreshRichEditor"), object: conversation.id)
        }
    }

    /// Builds a `UIDragItem` carrying pre-encoded export data for FlowDown document packages
    /// (`.fdmodel`, `.fdtemplate`, `.fdmcp`, `.fder`). Returns `nil` when encoding fails.
    static func fileDragItem(
        typeIdentifier: String,
        suggestedName: String,
        localObject: Any,
        encode: () throws -> Data,
    ) -> UIDragItem? {
        let data: Data
        do {
            data = try encode()
        } catch {
            Logger.app.errorFile("failed to encode item for drag: \(error.logCode)")
            return nil
        }
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: typeIdentifier, visibility: .all) { completion in
            completion(data, nil)
            return nil
        }
        provider.suggestedName = suggestedName
        let item = UIDragItem(itemProvider: provider)
        item.localObject = localObject
        return item
    }

    /// Loads dropped package data serially through `sharedDropImportQueue`.
    static func enqueueDroppedData(
        providers: [NSItemProvider],
        typeIdentifiers: [String],
        label: String,
        onData: @escaping @MainActor (Data) throws -> Void,
        onComplete: (@MainActor (_ imported: Int, _ errors: [Error]) -> Void)? = nil,
    ) {
        guard !providers.isEmpty else { return }
        sharedDropImportQueue.enqueue {
            var imported = 0
            var errors: [Error] = []
            for provider in providers {
                guard let data = await loadData(from: provider, matching: typeIdentifiers) else { continue }
                do {
                    try onData(data)
                    imported += 1
                } catch {
                    Logger.app.errorFile("failed to import dropped \(label): \(error.logCode)")
                    errors.append(error)
                }
            }
            onComplete?(imported, errors)
        }
    }

    /// Copies dropped files (or the raw data of a small one) into a temporary directory, passes the copied URLs
    /// to `handler` serially through `sharedDropImportQueue`, and cleans up temporary copies afterwards.
    static func enqueueDroppedFiles(
        providers: [NSItemProvider],
        typeIdentifiers: [String],
        fallbackExtension: String,
        handler: @escaping @MainActor ([URL]) async -> Void,
    ) {
        guard !providers.isEmpty else { return }
        sharedDropImportQueue.enqueue {
            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("FlowDownDrop-\(UUID().uuidString)", isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            } catch {
                Logger.app.errorFile("failed to create temporary drop directory: \(error.logCode)")
                return
            }
            defer { try? FileManager.default.removeItem(at: tempDir) }

            var copiedURLs: [URL] = []
            for (index, provider) in providers.enumerated() {
                if let url = await copyDroppedFile(
                    from: provider,
                    matching: typeIdentifiers,
                    into: tempDir,
                    index: index,
                    fallbackExtension: fallbackExtension,
                ) {
                    copiedURLs.append(url)
                }
            }
            guard !copiedURLs.isEmpty else { return }
            await handler(copiedURLs)
        }
    }

    private static func loadData(from provider: NSItemProvider, matching typeIdentifiers: [String]) async -> Data? {
        for typeID in typeIdentifiers where provider.hasItemConformingToTypeIdentifier(typeID) {
            if typeID == UTType.fileURL.identifier {
                let fileData: Data? = await withCheckedContinuation { continuation in
                    _ = provider.loadFileRepresentation(forTypeIdentifier: typeID) { url, _ in
                        let data = url.flatMap { try? Data(contentsOf: $0) }
                        continuation.resume(returning: data)
                    }
                }
                if let fileData, !fileData.isEmpty {
                    return fileData
                }
            } else {
                let rawData: Data? = await withCheckedContinuation { continuation in
                    _ = provider.loadDataRepresentation(forTypeIdentifier: typeID) { data, _ in
                        continuation.resume(returning: data)
                    }
                }
                if let rawData, !rawData.isEmpty {
                    return rawData
                }
            }
        }
        return nil
    }

    private static func copyDroppedFile(
        from provider: NSItemProvider,
        matching typeIdentifiers: [String],
        into directory: URL,
        index: Int,
        fallbackExtension: String,
    ) async -> URL? {
        for typeID in typeIdentifiers where provider.hasItemConformingToTypeIdentifier(typeID) {
            let preferredExt = UTType(typeID)?.preferredFilenameExtension ?? fallbackExtension
            let suggestedName = provider.suggestedName
            let (copied, hadFile): (URL?, Bool) = await withCheckedContinuation { continuation in
                _ = provider.loadFileRepresentation(forTypeIdentifier: typeID) { sourceURL, _ in
                    guard let sourceURL else {
                        continuation.resume(returning: (nil, false))
                        return
                    }
                    let originalName = sourceURL.lastPathComponent
                    let ext = sourceURL.pathExtension.isEmpty ? preferredExt : sourceURL.pathExtension
                    let baseName = originalName.isEmpty ? "DroppedItem-\(index)" : URL(fileURLWithPath: originalName).deletingPathExtension().lastPathComponent
                    let sanitizedBase = baseName.sanitizedFileName.isEmpty ? "DroppedItem-\(index)" : baseName.sanitizedFileName
                    let dest = directory.appendingPathComponent("\(index)-\(sanitizedBase)").appendingPathExtension(ext)
                    do {
                        try FileManager.default.copyItem(at: sourceURL, to: dest)
                        continuation.resume(returning: (dest, true))
                    } catch {
                        Logger.app.errorFile("failed to copy a dropped file: \(error.logCode)")
                        continuation.resume(returning: (nil, true))
                    }
                }
            }
            if let copied {
                return copied
            }
            // A model is gigabytes, too much for the memory.
            let type = UTType(typeID)
            if !hadFile, type != .fileURL, type?.conforms(to: .archive) != true, type?.conforms(to: .package) != true {
                let rawData: Data? = await withCheckedContinuation { continuation in
                    _ = provider.loadDataRepresentation(forTypeIdentifier: typeID) { data, _ in
                        continuation.resume(returning: data)
                    }
                }
                if let rawData, !rawData.isEmpty {
                    let base = suggestedName?.sanitizedFileName.nilIfEmpty ?? "DroppedItem-\(index)"
                    let existingExt = URL(fileURLWithPath: base).pathExtension
                    let fileName = existingExt.isEmpty ? "\(index)-\(base).\(preferredExt)" : "\(index)-\(base)"
                    let dest = directory.appendingPathComponent(fileName)
                    if (try? rawData.write(to: dest, options: [.atomic])) != nil {
                        return dest
                    }
                }
            }
        }
        return nil
    }

    private static func loadString(from provider: NSItemProvider) async -> String? {
        if provider.canLoadObject(ofClass: NSString.self) {
            return await withCheckedContinuation { continuation in
                _ = provider.loadObject(ofClass: NSString.self) { item, _ in
                    continuation.resume(returning: item as? String)
                }
            }
        }
        return await withCheckedContinuation { continuation in
            provider.loadDataRepresentation(forTypeIdentifier: UTType.plainText.identifier) { data, _ in
                let text = data.flatMap { String(data: $0, encoding: .utf8) }
                continuation.resume(returning: text)
            }
        }
    }

    private static func loadImageData(from provider: NSItemProvider) async -> Data? {
        if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
            let loaded: Data? = await withCheckedContinuation { continuation in
                provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
                    continuation.resume(returning: data)
                }
            }
            if let loaded, !loaded.isEmpty {
                return loaded
            }
        }
        if provider.canLoadObject(ofClass: UIImage.self) {
            return await withCheckedContinuation { continuation in
                _ = provider.loadObject(ofClass: UIImage.self) { object, _ in
                    let data = (object as? UIImage)?.pngData()
                    continuation.resume(returning: data)
                }
            }
        }
        return nil
    }
}
