import AppIntents
import Foundation
import UniformTypeIdentifiers

struct GenerateResponseIntent: AppIntent {
    static let title: LocalizedStringResource = "Generate Model Response"
    static let description = IntentDescription(LocalizedStringResource("Send a message and get the model's response. Shortcuts time out after about 30 seconds, so choose a fast model without heavy reasoning."), categoryName: LocalizedStringResource("Generation"))

    @Parameter(title: "Model", description: "Optional model override. Shortcuts time out after about 30 seconds, so choose a fast model without heavy reasoning.", default: nil) var model: ShortcutsEntities.ModelEntity?
    @Parameter(title: "Message", requestValueDialog: "What do you want to ask?") var message: String
    @Parameter(title: "Save to Conversation", default: false) var saveToConversation: Bool
    @Parameter(title: "Template", default: nil) var template: ShortcutsEntities.ChatTemplateEntity?
    @Parameter(title: "System Prompt", description: "Optional custom system prompt. Overrides the selected template and the app's default prompt.", default: nil) var systemPrompt: String?
    @Parameter(title: "Text Files", default: nil) var attachments: [IntentFile]?
    @Parameter(title: "Allow Web Reader", description: "Allow the model to fetch and read web pages from links when supported. May increase response time.", default: false) var webSearch: Bool

    static var parameterSummary: some ParameterSummary {
        When(\.$model, .hasAnyValue) {
            Summary("Send your \(\.$message) with the selected model") {
                \.$model
                \.$message
                \.$template
                \.$systemPrompt
                \.$attachments
                \.$webSearch
                \.$saveToConversation
            }
        } otherwise: {
            Summary("Send your \(\.$message) with the default model") {
                \.$model
                \.$message
                \.$template
                \.$systemPrompt
                \.$attachments
                \.$webSearch
                \.$saveToConversation
            }
        }
    }

    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        try await performGenerate(model: model, message: message, images: [], attachments: attachments ?? [], template: template, systemPrompt: systemPrompt, webSearch: webSearch, saveToConversation: saveToConversation, allowsImages: false)
    }
}

@available(iOS 18.0, macCatalyst 18.0, *)
struct GenerateChatResponseWithImagesIntent: AppIntent {
    static let title: LocalizedStringResource = "Generate Model Response (Can Send Image)"
    static let description = IntentDescription(LocalizedStringResource("Send a message with images and get the model's response. Shortcuts time out after about 30 seconds, so choose a fast model without heavy reasoning."), categoryName: LocalizedStringResource("Generation"))

    @Parameter(title: "Model", description: "Optional model override. Shortcuts time out after about 30 seconds, so choose a fast model without heavy reasoning.", default: nil) var model: ShortcutsEntities.ModelEntity?
    @Parameter(title: "Message", requestValueDialog: "What do you want to ask?") var message: String
    @Parameter(title: "Image", supportedContentTypes: [.image], requestValueDialog: "Select an image to include.") var image: IntentFile?
    @Parameter(title: "Additional Images", default: nil, supportedContentTypes: [.image]) var images: [IntentFile]?
    @Parameter(title: "Save to Conversation", default: false) var saveToConversation: Bool
    @Parameter(title: "Template", default: nil) var template: ShortcutsEntities.ChatTemplateEntity?
    @Parameter(title: "System Prompt", description: "Optional custom system prompt. Overrides the selected template and the app's default prompt.", default: nil) var systemPrompt: String?
    @Parameter(title: "Text Files", default: nil) var attachments: [IntentFile]?
    @Parameter(title: "Allow Web Reader", description: "Allow the model to fetch and read web pages from links when supported. May increase response time.", default: false) var webSearch: Bool

    static var parameterSummary: some ParameterSummary {
        When(\.$model, .hasAnyValue) {
            Summary("Send your \(\.$message) with the selected model") {
                \.$model
                \.$message
                \.$image
                \.$images
                \.$template
                \.$systemPrompt
                \.$attachments
                \.$webSearch
                \.$saveToConversation
            }
        } otherwise: {
            Summary("Send your \(\.$message) with the default model") {
                \.$model
                \.$message
                \.$image
                \.$images
                \.$template
                \.$systemPrompt
                \.$attachments
                \.$webSearch
                \.$saveToConversation
            }
        }
    }

    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        try await performGenerate(model: model, message: message, images: (image.map { [$0] } ?? []) + (images ?? []), attachments: attachments ?? [], template: template, systemPrompt: systemPrompt, webSearch: webSearch, saveToConversation: saveToConversation, allowsImages: true)
    }
}

private func performGenerate(
    model: ShortcutsEntities.ModelEntity?,
    message: String,
    images: [IntentFile],
    attachments: [IntentFile],
    template: ShortcutsEntities.ChatTemplateEntity?,
    systemPrompt: String?,
    webSearch: Bool,
    saveToConversation: Bool,
    allowsImages: Bool,
) async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
    if template != nil, systemPrompt?.nilIfEmpty == nil {
        try await ShortcutEnvironmentGuard.templatesLoaded()
    }
    let promptMode = try await MainActor.run {
        try InferenceIntentHandler.resolveConversationalPromptMode(customSystemPrompt: systemPrompt, templateEntity: template)
    }
    let response = try await InferenceIntentHandler.execute(
        model: model,
        message: message,
        images: images,
        audio: nil,
        attachments: attachments,
        options: .init(allowsImages: allowsImages, allowsAttachments: true, enableWebReader: webSearch, saveToConversation: saveToConversation, systemPromptMode: promptMode),
    )
    return .result(value: response, dialog: .verbatim(response))
}
