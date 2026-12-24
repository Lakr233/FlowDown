import Foundation
import UIKit

extension Notification.Name {
    static let EditorBehaviorChanged = Notification.Name("EditorBehaviorChanged")
}

enum EditorBehavior {
    static var pasteLargeTextContentAsFile = true { didSet { NotificationCenter.default.post(name: .EditorBehaviorChanged, object: nil) } }
    static var useConfirmationOnSend = false { didSet { NotificationCenter.default.post(name: .EditorBehaviorChanged, object: nil) } }
}

final class TemporaryStorage: Sendable {
    /// The conversation whose draft the files belong to.
    let id: String
    let storageDir: URL

    init(id: String) {
        self.id = id
        storageDir = RichEditorView.temporaryStorage.appendingPathComponent(id)
        try? FileManager.default.createDirectory(at: storageDir, withIntermediateDirectories: true)
    }

    func random() -> String { UUID().uuidString }
    func absoluteURL(_ suffix: String) -> URL { storageDir.appendingPathComponent(suffix) }
    private func uniqueName(ext: String) -> String { ext.isEmpty ? random() : "\(random()).\(ext)" }

    func write(_ data: Data, fileExtension: String) throws -> String {
        let suffix = uniqueName(ext: fileExtension)
        let url = absoluteURL(suffix)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        return suffix
    }

    func duplicateIfNeeded(_ file: URL) -> URL? {
        assert(file.isFileURL)
        if file.path.hasPrefix(storageDir.path) { return file }
        let url = absoluteURL(uniqueName(ext: file.pathExtension))
        return (try? FileManager.default.copyItem(at: file, to: url)) != nil ? url : nil
    }

    func removeAll() {
        try? FileManager.default.removeItem(at: storageDir)
        try? FileManager.default.createDirectory(at: storageDir, withIntermediateDirectories: true)
    }
}

extension RichEditorView {
    struct Object: Codable {
        var text: String
        var attachments: [Attachment]
        var options: [OptionKey: OptionValue]

        var hasEmptyContent: Bool { text.isEmpty && attachments.isEmpty }

        init(text: String = "", attachments: [Attachment] = [], options: [OptionKey: OptionValue] = [:]) {
            self.text = text
            self.attachments = attachments
            self.options = options
        }

        struct Attachment: Codable, Identifiable, Hashable {
            enum AttachmentType: String, Codable { case image, text, audio }
            /// The longest text file a conversation takes, from the user or from the model.
            static let maxTextCharacters = 1_000_000

            let id: UUID
            let type: AttachmentType
            var name: String
            var previewImage: Data
            var imageRepresentation: Data
            var textRepresentation: String
            var storageSuffix: String

            init(
                id: UUID = .init(),
                type: AttachmentType,
                name: String,
                previewImage: Data = Data(),
                imageRepresentation: Data = Data(),
                textRepresentation: String = "",
                storageSuffix: String = UUID().uuidString,
            ) {
                self.id = id
                self.type = type
                self.name = name
                self.previewImage = previewImage
                self.imageRepresentation = imageRepresentation
                self.textRepresentation = textRepresentation
                self.storageSuffix = storageSuffix
            }
        }

        enum OptionKey: String, Codable { case tools, storagePrefix, modelIdentifier }
        enum OptionValue: Codable { case string(String), bool(Bool), url(URL) }
    }
}

extension RichEditorView.Object.Attachment {
    static func makeImageAttachment(data: Data, storage: TemporaryStorage, name: String = "Image") async -> Self? {
        await makeImageAttachment(storage: storage, name: name) { ImageAttachmentProcessor.process(data: data) }
    }

    static func makeImageAttachment(image: UIImage, storage: TemporaryStorage, name: String = "Image") async -> Self? {
        await makeImageAttachment(storage: storage, name: name) { ImageAttachmentProcessor.process(image: image) }
    }

    private static func makeImageAttachment(storage: TemporaryStorage, name: String, process: @escaping @Sendable () -> ImageAttachmentProcessor.Result?) async -> Self? {
        guard let processed = await Task.detached(priority: .userInitiated, operation: process).value else { return nil }
        let preview = await Task.detached(priority: .userInitiated) { ImageAttachmentProcessor.previewData(for: processed.data) }.value
        guard let suffix = await Task.detached(priority: .utility, operation: { try? storage.write(processed.data, fileExtension: processed.fileExtension) }).value else { return nil }
        return Self(type: .image, name: name, previewImage: preview ?? Data(), imageRepresentation: processed.data, storageSuffix: suffix)
    }

    init?(file: URL, storage: TemporaryStorage) {
        guard let url = storage.duplicateIfNeeded(file) else { return nil }
        guard let content = try? String(contentsOf: file) else {
            if url != file { try? FileManager.default.removeItem(at: url) }
            return nil
        }
        self.init(type: .text, name: file.lastPathComponent, textRepresentation: content, storageSuffix: url.lastPathComponent)
    }

    static func makeAudioAttachment(transcoded: AudioTranscoder.Result, storage: TemporaryStorage?, suggestedName: String?) async throws -> Self {
        let ext = transcoded.format.isEmpty ? "m4a" : transcoded.format.lowercased()
        var duration = "0:00"
        if transcoded.duration.isFinite, transcoded.duration > 0 {
            let formatter = DateComponentsFormatter()
            formatter.unitsStyle = .positional
            formatter.allowedUnits = transcoded.duration >= 3600 ? [.hour, .minute, .second] : [.minute, .second]
            formatter.zeroFormattingBehavior = [.pad]
            duration = formatter.string(from: transcoded.duration) ?? "0:00"
        }
        let size = ByteCountFormatter.string(fromByteCount: Int64(transcoded.data.count), countStyle: .file)
        let description = "\(String(localized: "Duration: \(duration)"))\n\(String(localized: "Size: \(size)"))"
        let base = suggestedName?.nilIfEmpty ?? NSLocalizedString("Audio Clip", comment: "")
        let name = base.lowercased().hasSuffix(".\(ext)") ? base : "\(base).\(ext)"
        let suffix = if let storage { try storage.write(transcoded.data, fileExtension: ext) } else { "\(UUID().uuidString).\(ext)" }
        return Self(type: .audio, name: name, imageRepresentation: transcoded.data, textRepresentation: description, storageSuffix: suffix)
    }
}
