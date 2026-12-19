import Foundation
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
