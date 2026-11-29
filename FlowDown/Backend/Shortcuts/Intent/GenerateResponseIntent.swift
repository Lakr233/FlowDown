import AppIntents
import ChatClientKit
import Foundation
import UIKit
import UniformTypeIdentifiers

struct GenerateResponseIntent: AppIntent {
    static var title: LocalizedStringResource {
        "Generate Model Response"
    }

    static var description: IntentDescription {
        IntentDescription(
            LocalizedStringResource("Send a message and get the model's response."),
            categoryName: LocalizedStringResource("Generation"),
        )
    }

    @Parameter(title: "Model", default: nil)
    var model: ShortcutsEntities.ModelEntity?

    @Parameter(title: "Message", requestValueDialog: "What do you want to ask?")
    var message: String

    @Parameter(title: "Save to Conversation", default: false)
    var saveToConversation: Bool

    static var parameterSummary: some ParameterSummary {
        When(\.$model, .hasAnyValue) {
            Summary("Send your \(\.$message) with the selected model") {
                \.$model
                \.$message
                \.$saveToConversation
            }
        } otherwise: {
            Summary("Send your \(\.$message) with the default model") {
                \.$model
                \.$message
                \.$saveToConversation
            }
        }
    }

    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let response = try await InferenceIntentHandler.execute(
            model: model,
            message: message,
            image: nil,
            audio: nil,
            options: .init(
                allowsImages: false,
                saveToConversation: saveToConversation,
            ),
        )
        let dialog = IntentDialog(.init(stringLiteral: response))
        return .result(value: response, dialog: dialog)
    }
}

@available(iOS 18.0, macCatalyst 18.0, *)
struct GenerateChatResponseWithImagesIntent: AppIntent {
    static var title: LocalizedStringResource {
        "Generate Model Response (Can Send Image)"
    }

    static var description: IntentDescription {
        IntentDescription(
            LocalizedStringResource("Send a message and get the model's response."),
            categoryName: LocalizedStringResource("Generation"),
        )
    }

    @Parameter(title: "Model", default: nil)
    var model: ShortcutsEntities.ModelEntity?

    @Parameter(title: "Message", requestValueDialog: "What do you want to ask?")
    var message: String

    @Parameter(title: "Image", supportedContentTypes: [.image], requestValueDialog: "Select an image to include.")
    var image: IntentFile?

    @Parameter(title: "Save to Conversation", default: false)
    var saveToConversation: Bool

    static var parameterSummary: some ParameterSummary {
        When(\.$model, .hasAnyValue) {
            Summary("Send your \(\.$message) with the selected model") {
                \.$model
                \.$message
                \.$image
                \.$saveToConversation
            }
        } otherwise: {
            Summary("Send your \(\.$message) with the default model") {
                \.$model
                \.$message
                \.$image
                \.$saveToConversation
            }
        }
    }

    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let response = try await InferenceIntentHandler.execute(
            model: model,
            message: message,
            image: image,
            audio: nil,
            options: .init(
                allowsImages: true,
                saveToConversation: saveToConversation,
            ),
        )
        let dialog = IntentDialog(.init(stringLiteral: response))
        return .result(value: response, dialog: dialog)
    }
}
