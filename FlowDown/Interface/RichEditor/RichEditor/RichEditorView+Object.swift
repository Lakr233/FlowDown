import Foundation
import Storage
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
            /// The longest text file a conversation takes from the model (`Chat.addFile`).
            static let maxTextCharacters = 1_000_000
            /// The largest user text attachment accepted before rejection (32 MB UTF-8 bytes).
            static let maxTextBytes = 32 * 1024 * 1024
            /// Inline text threshold: attachments exceeding either limit are head/tail truncated and saved to `files/`.
            static let maxInlineTextLines = 200
            static let maxInlineTextCharacters = 65_535
            static let truncatedExcerptEdgeLines = 100
            static let truncatedExcerptEdgeCharacters = 30_000

            let id: UUID
            let type: AttachmentType
            var name: String
            var previewImage: Data
            var imageRepresentation: Data
            var textRepresentation: String
            var storageSuffix: String
            var isTruncated: Bool
            var totalLines: Int?
            var totalCharacters: Int?
            var originalByteCount: Int64?
            var stagedFileName: String?
            var conversationFile: String?

            /// Whether this truncated text attachment still has a readable full original (either staged for send
            /// or stored in `<conv>.fdconv/files/`). When the original was deleted (both nil), enabling tools would
            /// not let the model read the full file, so `"Cannot Read Full File"` alerts do not apply.
            var hasReadableFullTextOriginal: Bool {
                type == .text && isTruncated && (stagedFileName?.isEmpty == false || conversationFile?.isEmpty == false)
            }

            private enum CodingKeys: String, CodingKey {
                case id, type, name, previewImage, imageRepresentation, textRepresentation, storageSuffix
                case isTruncated, totalLines, totalCharacters, originalByteCount, stagedFileName, conversationFile
            }

            init(
                id: UUID = .init(),
                type: AttachmentType,
                name: String,
                previewImage: Data = Data(),
                imageRepresentation: Data = Data(),
                textRepresentation: String = "",
                storageSuffix: String = UUID().uuidString,
                isTruncated: Bool = false,
                totalLines: Int? = nil,
                totalCharacters: Int? = nil,
                originalByteCount: Int64? = nil,
                stagedFileName: String? = nil,
                conversationFile: String? = nil,
            ) {
                self.id = id
                self.type = type
                self.name = name
                self.previewImage = previewImage
                self.imageRepresentation = imageRepresentation
                self.textRepresentation = textRepresentation
                self.storageSuffix = storageSuffix
                self.isTruncated = isTruncated
                self.totalLines = totalLines
                self.totalCharacters = totalCharacters
                self.originalByteCount = originalByteCount
                self.stagedFileName = stagedFileName
                self.conversationFile = conversationFile
            }

            init(from decoder: any Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                id = try container.decode(UUID.self, forKey: .id)
                type = try container.decode(AttachmentType.self, forKey: .type)
                name = try container.decode(String.self, forKey: .name)
                previewImage = try container.decode(Data.self, forKey: .previewImage)
                imageRepresentation = try container.decode(Data.self, forKey: .imageRepresentation)
                textRepresentation = try container.decode(String.self, forKey: .textRepresentation)
                storageSuffix = try container.decode(String.self, forKey: .storageSuffix)
                isTruncated = try container.decodeIfPresent(Bool.self, forKey: .isTruncated) ?? false
                totalLines = try container.decodeIfPresent(Int.self, forKey: .totalLines)
                totalCharacters = try container.decodeIfPresent(Int.self, forKey: .totalCharacters)
                originalByteCount = try container.decodeIfPresent(Int64.self, forKey: .originalByteCount)
                stagedFileName = try container.decodeIfPresent(String.self, forKey: .stagedFileName)
                conversationFile = try container.decodeIfPresent(String.self, forKey: .conversationFile)
            }

            func encode(to encoder: any Encoder) throws {
                var container = encoder.container(keyedBy: CodingKeys.self)
                try container.encode(id, forKey: .id)
                try container.encode(type, forKey: .type)
                try container.encode(name, forKey: .name)
                try container.encode(previewImage, forKey: .previewImage)
                try container.encode(imageRepresentation, forKey: .imageRepresentation)
                try container.encode(textRepresentation, forKey: .textRepresentation)
                try container.encode(storageSuffix, forKey: .storageSuffix)
                if isTruncated { try container.encode(true, forKey: .isTruncated) }
                try container.encodeIfPresent(totalLines, forKey: .totalLines)
                try container.encodeIfPresent(totalCharacters, forKey: .totalCharacters)
                try container.encodeIfPresent(originalByteCount, forKey: .originalByteCount)
                try container.encodeIfPresent(stagedFileName, forKey: .stagedFileName)
                try container.encodeIfPresent(conversationFile, forKey: .conversationFile)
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
        guard let built = try? Self.makeTextAttachment(file: file, storage: storage) else { return nil }
        self = built
    }

    static func validatedStorageExtension(from fileName: String) -> String? {
        let raw = (fileName as NSString).pathExtension
            .trimmingCharacters(in: CharacterSet(charactersIn: ".").union(.whitespacesAndNewlines))
        guard !raw.isEmpty,
              raw.lowercased() != "pdf",
              raw.utf8.count <= 20,
              !raw.unicodeScalars.contains(where: {
                  $0 == "/" || $0 == "\\" || $0 == ":" || $0.properties.isWhitespace
                      || ConversationPackage.isForbiddenControlScalar($0)
              })
        else { return nil }
        return raw
    }

    static func sanitizedStorageExtension(from fileName: String, fallback: String = "txt") -> String {
        validatedStorageExtension(from: fileName) ?? fallback
    }

    static func makeTextAttachment(
        file: URL,
        storage: TemporaryStorage,
        stagingDirectory: URL = LargeTextAttachmentStaging.directory,
    ) throws -> Self {
        let prepared = try LargeTextAttachmentProcessor.prepare(
            fileURL: file,
            preferredName: file.lastPathComponent,
            stageOriginal: true,
            stagingDirectory: stagingDirectory,
        )
        let ext = sanitizedStorageExtension(from: file.lastPathComponent)
        let suffix: String
        do {
            suffix = try storage.write(Data(prepared.textRepresentation.utf8), fileExtension: ext)
        } catch {
            LargeTextAttachmentStaging.remove(fileName: prepared.stagedFileName, in: stagingDirectory)
            throw error
        }
        return Self(
            type: .text,
            name: file.lastPathComponent,
            textRepresentation: prepared.textRepresentation,
            storageSuffix: suffix,
            isTruncated: prepared.isTruncated,
            totalLines: prepared.isTruncated ? prepared.totalLines : nil,
            totalCharacters: prepared.isTruncated ? prepared.totalCharacters : nil,
            originalByteCount: prepared.isTruncated ? prepared.originalByteCount : nil,
            stagedFileName: prepared.stagedFileName,
        )
    }

    static func makeTextAttachment(
        text: String,
        name: String,
        storage: TemporaryStorage,
        stagingDirectory: URL = LargeTextAttachmentStaging.directory,
    ) throws -> Self {
        let prepared = try LargeTextAttachmentProcessor.prepare(
            text: text,
            preferredName: name,
            stageOriginal: true,
            stagingDirectory: stagingDirectory,
        )
        let safeExt = sanitizedStorageExtension(from: name)
        let suffix: String
        do {
            suffix = try storage.write(Data(prepared.textRepresentation.utf8), fileExtension: safeExt)
        } catch {
            LargeTextAttachmentStaging.remove(fileName: prepared.stagedFileName, in: stagingDirectory)
            throw error
        }
        return Self(
            type: .text,
            name: name,
            textRepresentation: prepared.textRepresentation,
            storageSuffix: suffix,
            isTruncated: prepared.isTruncated,
            totalLines: prepared.isTruncated ? prepared.totalLines : nil,
            totalCharacters: prepared.isTruncated ? prepared.totalCharacters : nil,
            originalByteCount: prepared.isTruncated ? prepared.originalByteCount : nil,
            stagedFileName: prepared.stagedFileName,
        )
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
