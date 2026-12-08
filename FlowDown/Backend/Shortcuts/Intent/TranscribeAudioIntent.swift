import AppIntents
import Foundation
import UniformTypeIdentifiers

@available(iOS 18.0, macCatalyst 18.0, *)
struct TranscribeAudioIntent: AppIntent {
    static var title: LocalizedStringResource {
        "Transcribe Audio"
    }

    static var description: IntentDescription {
        IntentDescription(
            LocalizedStringResource("Convert an audio recording into text using a model that supports audio input. Shortcuts time out after about 30 seconds, so choose a fast audio-capable model without heavy reasoning."),
            categoryName: LocalizedStringResource("Transcription"),
        )
    }

    @Parameter(
        title: "Model",
        description: "Optional model override. Shortcuts time out after about 30 seconds, so choose a fast model without heavy reasoning.",
        default: nil,
    )
    var model: ShortcutsEntities.ModelEntity?

    @Parameter(
        title: "Audio",
        supportedContentTypes: [.audio],
        requestValueDialog: "Which audio file should be transcribed?",
    )
    var audio: IntentFile

    @Parameter(
        title: "Language Hint",
        default: nil,
        requestValueDialog: "What language is primarily spoken?",
    )
    var languageHint: String?

    @Parameter(title: "Save to Conversation", default: false)
    var saveToConversation: Bool

    static var parameterSummary: some ParameterSummary {
        When(\.$model, .hasAnyValue) {
            Summary("Transcribe the selected \(\.$audio) with the chosen model") {
                \.$model
                \.$audio
                \.$languageHint
                \.$saveToConversation
            }
        } otherwise: {
            Summary("Transcribe the selected \(\.$audio) with the default model") {
                \.$model
                \.$audio
                \.$languageHint
                \.$saveToConversation
            }
        }
    }

    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let trimmedHint = languageHint?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty

        var systemLines: [String] = [
            "You are a fast, accurate transcription assistant. Transcribe the provided audio recording into written text with clear punctuation.",
            "Return only the transcription directly without extra commentary or overthinking.",
        ]
        if let trimmedHint {
            systemLines.append("The recording is primarily in \(trimmedHint).")
        }

        let response = try await InferenceIntentHandler.execute(
            model: model,
            message: "Transcribe the attached audio recording.",
            image: nil,
            audio: audio,
            options: .init(
                allowsImages: false,
                allowsAudio: true,
                saveToConversation: saveToConversation,
                titleSource: .custom(Self.conversationTitleHint(from: audio)),
                systemPromptMode: .isolated(systemLines.joined(separator: " ")),
            ),
        )

        let dialog = IntentDialog(.init(stringLiteral: response))
        return .result(value: response, dialog: dialog)
    }

    static func conversationTitleHint(from file: IntentFile) -> String? {
        let filename = file.filename.trimmingCharacters(in: .whitespacesAndNewlines)
        if !filename.isEmpty {
            let base = (filename as NSString).deletingPathExtension
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !base.isEmpty {
                return base
            }
        }
        if let url = file.fileURL {
            let base = url.deletingPathExtension().lastPathComponent
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !base.isEmpty {
                return base
            }
        }
        return nil
    }
}
