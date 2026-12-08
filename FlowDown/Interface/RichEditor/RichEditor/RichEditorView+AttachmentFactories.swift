//
//  RichEditorView+AttachmentFactories.swift
//  RichEditor
//

import Foundation
import UIKit

extension RichEditorView.Object.Attachment {
    /// Processes the encoded picture off the main thread and stores the result
    /// next to a preview of it.
    static func makeImageAttachment(
        data: Data,
        storage: TemporaryStorage,
        name: String = "Image",
    ) async -> Self? {
        let processed = await Task.detached(priority: .userInitiated) {
            ImageAttachmentProcessor.process(data: data)
        }.value
        guard let processed else { return nil }
        return await storeImageAttachment(processed, storage: storage, name: name)
    }

    /// Processes a picture that is already decoded off the main thread.
    static func makeImageAttachment(
        image: UIImage,
        storage: TemporaryStorage,
        name: String = "Image",
    ) async -> Self? {
        let processed = await Task.detached(priority: .userInitiated) {
            ImageAttachmentProcessor.process(image: image)
        }.value
        guard let processed else { return nil }
        return await storeImageAttachment(processed, storage: storage, name: name)
    }

    private static func storeImageAttachment(
        _ processed: ImageAttachmentProcessor.Result,
        storage: TemporaryStorage,
        name: String,
    ) async -> Self? {
        let suffix = storage.random() + "." + processed.fileExtension
        let url = storage.absoluteURL(suffix)
        let preview = await Task.detached(priority: .userInitiated) {
            ImageAttachmentProcessor.previewData(for: processed.data)
        }.value

        let written = await Task.detached(priority: .utility) { () -> Bool in
            do {
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(),
                    withIntermediateDirectories: true,
                )
                try processed.data.write(to: url, options: .atomic)
                return true
            } catch {
                return false
            }
        }.value
        guard written else { return nil }

        return .init(
            type: .image,
            name: name,
            previewImage: preview ?? .init(),
            imageRepresentation: processed.data,
            textRepresentation: "",
            storageSuffix: suffix,
        )
    }
}

extension RichEditorView.Object.Attachment {
    init?(file: URL, storage: TemporaryStorage) {
        guard let url = storage.duplicateIfNeeded(file) else { return nil }
        do {
            let content = try String(contentsOf: file)
            self.init(
                type: .text,
                name: file.lastPathComponent,
                previewImage: .init(),
                imageRepresentation: .init(),
                textRepresentation: content,
                storageSuffix: url.lastPathComponent,
            )
        } catch {
            // the file could not be read as text, so the copy made above is never used
            if url != file { try? FileManager.default.removeItem(at: url) }
            return nil
        }
    }
}

extension RichEditorView.Object.Attachment {
    private static func formattedDuration(_ duration: TimeInterval) -> String {
        guard duration.isFinite,
              duration > 0
        else { return "0:00" }
        let formatter = DateComponentsFormatter()
        formatter.unitsStyle = .positional
        formatter.allowedUnits = duration >= 3600 ? [.hour, .minute, .second] : [.minute, .second]
        formatter.zeroFormattingBehavior = [.pad]
        return formatter.string(from: duration) ?? "0:00"
    }

    private static func normalizedName(_ suggested: String?, fileExtension: String) -> String {
        var base = suggested?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if base.isEmpty {
            base = NSLocalizedString("Audio Clip", comment: "")
        }
        if base.lowercased().hasSuffix(".\(fileExtension.lowercased())") {
            return base
        }
        return base + ".\(fileExtension)"
    }

    private static func writeAudioData(
        _ data: Data,
        to storage: TemporaryStorage,
        fileExtension: String
    ) throws -> String {
        var suffix = storage.random()
        if !fileExtension.isEmpty {
            suffix += ".\(fileExtension)"
        }
        let url = storage.absoluteURL(suffix)
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true,
        )
        try data.write(to: url, options: .atomic)
        return suffix
    }

    static func makeAudioAttachment(
        transcoded: AudioTranscoder.Result,
        storage: TemporaryStorage?,
        suggestedName: String?,
    ) async throws -> Self {
        let fileExtension = transcoded.format.isEmpty ? "m4a" : transcoded.format.lowercased()
        let formattedDuration = formattedDuration(transcoded.duration)
        let formattedSize = ByteCountFormatter.string(fromByteCount: Int64(transcoded.data.count), countStyle: .file)
        let durationLine = String(localized: "Duration: \(formattedDuration)")
        let sizeLine = String(localized: "Size: \(formattedSize)")
        let textDescription = [durationLine, sizeLine].joined(separator: "\n")

        let name = normalizedName(suggestedName, fileExtension: fileExtension)
        let suffix: String = if let storage {
            try writeAudioData(transcoded.data, to: storage, fileExtension: fileExtension)
        } else {
            UUID().uuidString + ".\(fileExtension)"
        }

        return .init(
            type: .audio,
            name: name,
            previewImage: .init(),
            imageRepresentation: transcoded.data,
            textRepresentation: textDescription,
            storageSuffix: suffix,
        )
    }
}
