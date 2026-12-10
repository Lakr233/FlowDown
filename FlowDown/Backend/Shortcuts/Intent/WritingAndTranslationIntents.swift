import AppIntents
import Foundation
import UniformTypeIdentifiers

enum TranslationLanguage: String, AppEnum, CaseIterable {
    case arabic = "العربية", polish = "Polski", german = "Deutsch"
    case russian = "Русский", french = "Français", korean = "한국어"
    case dutch = "Nederlands", portugueseBrazil = "Português (Brasil)", japanese = "日本語"
    case thai = "ไทย", turkish = "Türkçe", ukrainian = "Українська"
    case spanishSpain = "Español (España)", italian = "Italiano", hindi = "हिन्दी"
    case indonesian = "Bahasa Indonesia", englishUS = "English (US)", englishUK = "English (UK)"
    case vietnamese = "Tiếng Việt", chineseTraditional = "繁體中文", chineseSimplified = "简体中文"

    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Language")
    static let caseDisplayRepresentations: [TranslationLanguage: DisplayRepresentation] = [
        .arabic: "العربية", .polish: "Polski", .german: "Deutsch",
        .russian: "Русский", .french: "Français", .korean: "한국어",
        .dutch: "Nederlands", .portugueseBrazil: "Português (Brasil)", .japanese: "日本語",
        .thai: "ไทย", .turkish: "Türkçe", .ukrainian: "Українська",
        .spanishSpain: "Español (España)", .italian: "Italiano", .hindi: "हिन्दी",
        .indonesian: "Bahasa Indonesia", .englishUS: "English (US)", .englishUK: "English (UK)",
        .vietnamese: "Tiếng Việt", .chineseTraditional: "繁體中文", .chineseSimplified: "简体中文",
    ]
}

struct TranslateTextIntent: AppIntent {
    static let title: LocalizedStringResource = "Translate Text"
    static let description = IntentDescription(LocalizedStringResource("Translate text into a target language using a selected model. Shortcuts time out after about 30 seconds, so choose a fast model without heavy reasoning."), categoryName: LocalizedStringResource("Translation"))

    @Parameter(title: "Model", description: "Optional model override. Shortcuts time out after about 30 seconds, so choose a fast model without heavy reasoning.", default: nil) var model: ShortcutsEntities.ModelEntity?
    @Parameter(title: "Text", requestValueDialog: "What text should be translated?") var text: String
    @Parameter(title: "Target Language") var targetLanguage: TranslationLanguage

    static var parameterSummary: some ParameterSummary {
        When(\.$model, .hasAnyValue) {
            Summary("Translate \(\.$text) into \(\.$targetLanguage)") {
                \.$model
                \.$text
                \.$targetLanguage
            }
        } otherwise: {
            Summary("Translate \(\.$text) into \(\.$targetLanguage) using the default model") {
                \.$model
                \.$text
                \.$targetLanguage
            }
        }
    }

    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let directive = """
        You are a professional translator. Translate the user's message directly into \(targetLanguage.rawValue).

        Strict Rules:
        1. Line-by-Line Correspondence: Keep the exact same number of lines as the source text. Do not merge or split lines.
        2. Pure Output: Output ONLY the translated text. No commentary, no preamble, no quotes, and no unnecessary reasoning.
        3. Plain Text: Do NOT add Markdown, XML tags, or extra formatting unless present in the source.
        4. Empty Lines: Preserve empty lines in place.
        """
        return try await InferenceIntentHandler.runTextTransform(model: model, text: text, directive: directive)
    }
}

struct SummarizeTextIntent: AppIntent {
    static let title: LocalizedStringResource = "Summarize Text"
    static let description = IntentDescription(LocalizedStringResource("Summarize content into a short paragraph. Shortcuts time out after about 30 seconds, so choose a fast model without heavy reasoning."), categoryName: LocalizedStringResource("Writing Assistance"))

    @Parameter(title: "Model", description: "Optional model override. Shortcuts time out after about 30 seconds, so choose a fast model without heavy reasoning.", default: nil) var model: ShortcutsEntities.ModelEntity?
    @Parameter(title: "Content", requestValueDialog: "What text should be summarized?") var text: String

    static var parameterSummary: some ParameterSummary {
        When(\.$model, .hasAnyValue) {
            Summary("Summarize the provided text") {
                \.$model
                \.$text
            }
        } otherwise: {
            Summary("Summarize the provided text with the default model") {
                \.$model
                \.$text
            }
        }
    }

    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        try await InferenceIntentHandler.runTextTransform(model: model, text: text, directive: "Summarize the user's text into a single concise paragraph that captures the main ideas. Respond directly in the same language as the input, with the summary only and no extra commentary.")
    }
}

struct SummarizeTextUsingListIntent: AppIntent {
    static let title: LocalizedStringResource = "Summarize Text as List"
    static let description = IntentDescription(LocalizedStringResource("Summarize content into a list of key points. Shortcuts time out after about 30 seconds, so choose a fast model without heavy reasoning."), categoryName: LocalizedStringResource("Writing Assistance"))

    @Parameter(title: "Model", description: "Optional model override. Shortcuts time out after about 30 seconds, so choose a fast model without heavy reasoning.", default: nil) var model: ShortcutsEntities.ModelEntity?
    @Parameter(title: "Content", requestValueDialog: "What text should be summarized?") var text: String

    static var parameterSummary: some ParameterSummary {
        When(\.$model, .hasAnyValue) {
            Summary("List the key points from the text") {
                \.$model
                \.$text
            }
        } otherwise: {
            Summary("List the key points using the default model") {
                \.$model
                \.$text
            }
        }
    }

    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        try await InferenceIntentHandler.runTextTransform(model: model, text: text, directive: "Summarize the user's text into a concise list of short bullet points highlighting the essential facts. Respond directly in the same language as the input, with the bullet list only and no extra commentary.")
    }
}

struct ImproveWritingMoreProfessionalIntent: AppIntent {
    static let title: LocalizedStringResource = "Improve Writing - Professional"
    static let description = IntentDescription(LocalizedStringResource("Rewrite text in a more professional tone while preserving meaning. Shortcuts time out after about 30 seconds, so choose a fast model without heavy reasoning."), categoryName: LocalizedStringResource("Writing Assistance"))

    @Parameter(title: "Model", description: "Optional model override. Shortcuts time out after about 30 seconds, so choose a fast model without heavy reasoning.", default: nil) var model: ShortcutsEntities.ModelEntity?
    @Parameter(title: "Content", requestValueDialog: "What text should be rewritten?") var text: String

    static var parameterSummary: some ParameterSummary {
        When(\.$model, .hasAnyValue) {
            Summary("Rewrite the text with a professional tone") {
                \.$model
                \.$text
            }
        } otherwise: {
            Summary("Rewrite the text professionally using the default model") {
                \.$model
                \.$text
            }
        }
    }

    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        try await InferenceIntentHandler.runTextTransform(model: model, text: text, directive: "Rewrite the user's text so it reads professional, confident, and concise while preserving the original meaning and language. Reply directly with the revised text only and no extra commentary.")
    }
}

struct ImproveWritingMoreFriendlyIntent: AppIntent {
    static let title: LocalizedStringResource = "Improve Writing - Friendly"
    static let description = IntentDescription(LocalizedStringResource("Rewrite text with a warmer and more approachable tone. Shortcuts time out after about 30 seconds, so choose a fast model without heavy reasoning."), categoryName: LocalizedStringResource("Writing Assistance"))

    @Parameter(title: "Model", description: "Optional model override. Shortcuts time out after about 30 seconds, so choose a fast model without heavy reasoning.", default: nil) var model: ShortcutsEntities.ModelEntity?
    @Parameter(title: "Content", requestValueDialog: "What text should be rewritten?") var text: String

    static var parameterSummary: some ParameterSummary {
        When(\.$model, .hasAnyValue) {
            Summary("Rewrite the text with a friendly tone") {
                \.$model
                \.$text
            }
        } otherwise: {
            Summary("Rewrite the text in a friendly tone using the default model") {
                \.$model
                \.$text
            }
        }
    }

    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        try await InferenceIntentHandler.runTextTransform(model: model, text: text, directive: "Rewrite the user's text to sound warm, friendly, and easy to understand while preserving the original meaning and language. Reply directly with the revised text only and no extra commentary.")
    }
}

struct ImproveWritingMoreConciseIntent: AppIntent {
    static let title: LocalizedStringResource = "Improve Writing - Concise"
    static let description = IntentDescription(LocalizedStringResource("Trim text to be more concise without losing the key message. Shortcuts time out after about 30 seconds, so choose a fast model without heavy reasoning."), categoryName: LocalizedStringResource("Writing Assistance"))

    @Parameter(title: "Model", description: "Optional model override. Shortcuts time out after about 30 seconds, so choose a fast model without heavy reasoning.", default: nil) var model: ShortcutsEntities.ModelEntity?
    @Parameter(title: "Content", requestValueDialog: "What text should be rewritten?") var text: String

    static var parameterSummary: some ParameterSummary {
        When(\.$model, .hasAnyValue) {
            Summary("Make the text more concise") {
                \.$model
                \.$text
            }
        } otherwise: {
            Summary("Make the text concise using the default model") {
                \.$model
                \.$text
            }
        }
    }

    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        try await InferenceIntentHandler.runTextTransform(model: model, text: text, directive: "Rewrite the user's text to be more concise and direct while keeping all essential details and the original language. Reply directly with the revised text only and no extra commentary.")
    }
}

@available(iOS 18.0, macCatalyst 18.0, *)
struct TranscribeAudioIntent: AppIntent {
    static let title: LocalizedStringResource = "Transcribe Audio"
    static let description = IntentDescription(LocalizedStringResource("Convert an audio recording into text using a model that supports audio input. Shortcuts time out after about 30 seconds, so choose a fast audio-capable model without heavy reasoning."), categoryName: LocalizedStringResource("Transcription"))

    @Parameter(title: "Model", description: "Optional model override. Shortcuts time out after about 30 seconds, so choose a fast model without heavy reasoning.", default: nil) var model: ShortcutsEntities.ModelEntity?
    @Parameter(title: "Audio", supportedContentTypes: [.audio], requestValueDialog: "Which audio file should be transcribed?") var audio: IntentFile
    @Parameter(title: "Language Hint", default: nil, requestValueDialog: "What language is primarily spoken?") var languageHint: String?
    @Parameter(title: "Save to Conversation", default: false) var saveToConversation: Bool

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
        var systemLines = [
            "You are a fast, accurate transcription assistant. Transcribe the provided audio recording into written text with clear punctuation.",
            "Return only the transcription directly without extra commentary or overthinking.",
        ]
        if let hint = languageHint?.nilIfEmpty { systemLines.append("The recording is primarily in \(hint).") }

        let response = try await InferenceIntentHandler.execute(
            model: model,
            message: "Transcribe the attached audio recording.",
            image: nil,
            audio: audio,
            options: .init(allowsImages: false, allowsAudio: true, saveToConversation: saveToConversation, titleSource: .custom(Self.conversationTitleHint(from: audio)), systemPromptMode: .isolated(systemLines.joined(separator: " "))),
        )
        return .result(value: response, dialog: .verbatim(response))
    }

    static func conversationTitleHint(from file: IntentFile) -> String? {
        file.filename.nilIfEmpty.flatMap { ($0 as NSString).deletingPathExtension.nilIfEmpty }
            ?? file.fileURL?.deletingPathExtension().lastPathComponent.nilIfEmpty
    }
}
