//
//  FillConversationMessageIntent.swift
//  FlowDown
//
//  Created by qaq on 12/11/2025.
//

import AppIntents
import Foundation
import Storage
import UIKit

struct FillConversationMessageIntent: AppIntent {
    static var title: LocalizedStringResource {
        "Fill Conversation Message"
    }

    static var description: IntentDescription {
        IntentDescription(
            LocalizedStringResource("Add text, images, or audio to the rich editor's temporary storage for the selected conversation."),
            categoryName: LocalizedStringResource("Conversations"),
        )
    }

    @Parameter(title: "Conversation")
    var conversation: ShortcutsEntities.ConversationEntity

    @Parameter(title: "Text", default: "")
    var text: String

    @Parameter(title: "Images")
    var images: [IntentFile]?

    @Parameter(title: "Audio")
    var audio: IntentFile?

    static var parameterSummary: some ParameterSummary {
        Summary("Fill message for \(\.$conversation)") {
            \.$conversation
            \.$text
            \.$images
            \.$audio
        }
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        try ShortcutEnvironmentGuard.ensureBootstrapped()

        let identifier = conversation.id
        let exists = await MainActor.run {
            sdb.conversationWith(identifier: identifier) != nil
        }
        guard exists else {
            throw ShortcutUtilitiesError.conversationNotFound
        }

        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let storage = TemporaryStorage(id: identifier)
        let storageDirectory = storage.storageDir

        // Keep file I/O, image decoding, and audio transcoding off the main actor.
        let attachmentsToAppend = try await prepareAttachments(
            images: images,
            audio: audio,
            storage: storage,
        )

        await MainActor.run {
            var editorObject = ConversationManager.shared.getRichEditorObject(identifier: identifier)
                ?? RichEditorView.Object()

            if !trimmedText.isEmpty {
                if editorObject.text.isEmpty {
                    editorObject.text = trimmedText
                } else {
                    editorObject.text += "\n" + trimmedText
                }
            }

            if !attachmentsToAppend.isEmpty {
                editorObject.attachments.append(contentsOf: attachmentsToAppend)
            }

            if editorObject.options[.storagePrefix] == nil {
                editorObject.options[.storagePrefix] = .url(storageDirectory)
            }

            ConversationManager.shared.setRichEditorObject(identifier: identifier, editorObject)
        }

        // Flush draft persistence synchronously before returning so a background
        // Shortcuts process never loses the draft to the 1-second UI debounce.
        await ConversationManager.shared.saveRichEditorObjectsNow()

        await MainActor.run {
            NotificationCenter.default.post(
                name: NSNotification.Name("RefreshRichEditor"),
                object: identifier,
            )
        }

        let message = String(localized: "Message filled successfully")
        let dialog = IntentDialog(.init(stringLiteral: message))
        return .result(dialog: dialog)
    }

    private func prepareAttachments(
        images: [IntentFile]?,
        audio: IntentFile?,
        storage: TemporaryStorage,
    ) async throws -> [RichEditorView.Object.Attachment] {
        var attachmentsToAppend: [RichEditorView.Object.Attachment] = []

        if let images, !images.isEmpty {
            for file in images {
                let data = (try? ShortcutFileReader.readData(from: file)) ?? Data()
                guard !data.isEmpty else { continue }
                if let attachment = await RichEditorView.Object.Attachment.makeImageAttachment(
                    data: data,
                    storage: storage,
                ) {
                    attachmentsToAppend.append(attachment)
                }
            }
        }

        if let audio {
            let data: Data
            do {
                data = try ShortcutFileReader.readData(from: audio)
            } catch {
                throw ShortcutError.invalidAudio
            }
            guard !data.isEmpty else {
                throw ShortcutError.invalidAudio
            }

            let filename = audio.filename.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                ?? audio.fileURL?.lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            let fileExtension = ShortcutFileReader.inferredFileExtension(from: audio)

            let transcoded: AudioTranscoder.Result
            do {
                transcoded = try await AudioTranscoder.transcode(
                    data: data,
                    fileExtension: fileExtension,
                    output: .mediumQualityM4A,
                )
            } catch {
                throw ShortcutError.invalidAudio
            }

            let attachment = try await RichEditorView.Object.Attachment.makeAudioAttachment(
                transcoded: transcoded,
                storage: storage,
                suggestedName: filename,
            )
            attachmentsToAppend.append(attachment)
        }

        return attachmentsToAppend
    }
}
