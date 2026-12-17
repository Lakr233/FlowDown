import ChatClientKit
import Foundation
import KWWKAI
import Storage
import UIKit

/// The images a model generates (`AssistantBlock.image`, yellowplushq/kwwk#392), kept as today's path keeps them
/// (`doMainInferenceOnce`): each valid image in a user row of its own after the reply, an attachment holder holding the
/// image as an attachment named "Generated Image" ("Generated Image #2", …) with the text "Received an image"; a reply that
/// brought images and no text says "Received an image" ("Received 2 images."). The converter writes those rows as a user
/// record with the image block and the text, `fd.attachmentHolder`, no group; the 6.0 path writes the same records
/// (`FDConvSession`), and sends a live reply's images as the file sends them (`KWWKRequestPasses.replacingGeneratedImages`).
enum KWWKGeneratedImages {
    /// The text of a holder of a generated image, today's.
    static var holderText: String { String(localized: "Received an image") }

    /// Today's text of a reply that brought `count` images and no text.
    static func replyText(count: Int) -> String {
        count > 1 ? String(localized: "Received \(count) images.") : String(localized: "Received an image")
    }

    /// The bytes kept for an image, as today keeps them: nil when the payload is not an image (today skips it with a
    /// warning), otherwise the bytes a request carries (`ImageAttachmentProcessor.sendablePayload`) or, when there are
    /// none, the bytes as they came.
    static func stored(_ image: KWWKAI.ImageContent) -> Data? {
        guard let data = Data(base64Encoded: image.data, options: .ignoreUnknownCharacters), !data.isEmpty else { return nil }
        guard UIImage(data: data) != nil else {
            Logger.model.warning("[KWWK] skip invalid generated image payload (size: \(data.count) bytes)")
            return nil
        }
        return ImageAttachmentProcessor.sendablePayload(for: data)?.data ?? data
    }

    /// The attachment of the `sequence`th image kept of a reply (from 1), as today makes it.
    static func attachment(_ stored: Data, sequence: Int) -> RichEditorView.Object.Attachment {
        let name = sequence > 1 ? String(localized: "Generated Image #\(sequence)") : String(localized: "Generated Image")
        return .init(type: .image, name: name, previewImage: stored, imageRepresentation: stored, textRepresentation: "", storageSuffix: UUID().uuidString)
    }

    /// The images of a reply's content, in order.
    static func images(of content: [KWWKAI.AssistantBlock]) -> [KWWKAI.ImageContent] {
        content.compactMap { if case let .image(image) = $0 { image } else { nil } }
    }

    /// What the holders of the images kept (`stored`) send, as `KWWKProjectionBridge` sends a holder record: the image as
    /// today renders an attachment for a model (`ConversationAttachmentRenderer`; nothing for a model without `.visual`),
    /// then the text.
    static func holderMessages(_ stored: [Data], capabilities: Set<ModelCapabilities>, timestamp: Int64) async -> [KWWKAI.Message] {
        var messages: [KWWKAI.Message] = []
        for (index, data) in stored.enumerated() {
            let rendered = await ConversationAttachmentRenderer.messages(for: [attachment(data, sequence: index + 1)], modelCapabilities: capabilities)
            for case let .user(content, _) in rendered {
                messages.append(.user(KWWKAI.UserMessage(content: KWWKProjectionBridge.userBlocks(content), timestamp: timestamp)))
            }
            messages.append(.user(KWWKAI.UserMessage(text: holderText, timestamp: timestamp)))
        }
        return messages
    }
}
