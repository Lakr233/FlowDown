import ChatClientKit
import Foundation
import KWWKAI
import Storage
import UIKit

/// Images a model generates (`AssistantBlock.image`, yellowplushq/kwwk#392) on the 6.0 path: stored natively inside
/// `PIAssistantMessage.content` and rendered left-aligned inside `AiMessageView` (never as fake right-side user holder
/// bubbles or `"Received an image"` text). At request projection time only, when the target model supports `.visual`,
/// each image is projected into a transient wire-only user image message so OpenAI-compatible gateways that reject
/// `image_url` inside `role: "assistant"` still support multi-turn visual follow-ups.
enum KWWKGeneratedImages {
    /// The bytes kept for an image: nil when the payload is not a valid image, otherwise the sendable bytes
    /// (`ImageAttachmentProcessor.sendablePayload`) or, when none, the raw bytes as received.
    static func stored(_ image: KWWKAI.ImageContent) -> Data? {
        guard let data = Data(base64Encoded: image.data, options: .ignoreUnknownCharacters), !data.isEmpty else { return nil }
        guard UIImage(data: data) != nil else {
            Logger.model.warning("[KWWK] skip invalid generated image payload (size: \(data.count) bytes)")
            return nil
        }
        return ImageAttachmentProcessor.sendablePayload(for: data)?.data ?? data
    }

    /// The attachment of the `sequence`th image kept of a reply (1-based).
    static func attachment(_ stored: Data, sequence: Int) -> RichEditorView.Object.Attachment {
        let name = sequence > 1 ? String(localized: "Generated Image #\(sequence)") : String(localized: "Generated Image")
        return .init(type: .image, name: name, previewImage: stored, imageRepresentation: stored, textRepresentation: "", storageSuffix: UUID().uuidString)
    }

    /// The images of a reply's content, in order.
    static func images(of content: [KWWKAI.AssistantBlock]) -> [KWWKAI.ImageContent] {
        content.compactMap { if case let .image(image) = $0 { image } else { nil } }
    }

    /// Transient wire-only carrier messages for generated images (never persisted to `.fdconv` or displayed in UI).
    /// Returns `[.user([.image(...)])]` per image when `capabilities.contains(.visual)`, and `[]` otherwise.
    static func carrierMessages(_ stored: [Data], capabilities: Set<ModelCapabilities>, timestamp: Int64) async -> [KWWKAI.Message] {
        guard capabilities.contains(.visual), !stored.isEmpty else { return [] }
        let attachments = stored.enumerated().map { attachment($0.element, sequence: $0.offset + 1) }
        return await carrierMessages(attachments: attachments, capabilities: capabilities, timestamp: timestamp)
    }

    /// Transient wire-only carrier messages built from stored editor attachments on an assistant record.
    static func carrierMessages(
        attachments: [RichEditorView.Object.Attachment], capabilities: Set<ModelCapabilities>, timestamp: Int64,
    ) async -> [KWWKAI.Message] {
        guard capabilities.contains(.visual) else { return [] }
        let valid = attachments.filter { $0.type == .image && !$0.imageRepresentation.isEmpty }
        guard !valid.isEmpty else { return [] }
        var messages: [KWWKAI.Message] = []
        for rendered in await ConversationAttachmentRenderer.messages(for: valid, modelCapabilities: capabilities) {
            if case let .user(content, _) = rendered {
                messages.append(.user(KWWKAI.UserMessage(content: KWWKProjectionBridge.userBlocks(content), timestamp: timestamp)))
            }
        }
        return messages
    }
}
