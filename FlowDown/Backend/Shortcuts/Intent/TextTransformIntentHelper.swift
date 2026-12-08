//
//  TextTransformIntentHelper.swift
//  FlowDown
//
//  Created by 秋星桥 on 8/12/26.
//

import AppIntents
import Foundation

/// Shared body of every "run this directive over the user's text" shortcut.
/// Places the task directive in an isolated system message so user chat
/// prompts never leak into utility output and responses stay direct inside
/// Shortcuts' ~30-second timeout.
enum TextTransformIntentHelper {
    static func perform(
        model: ShortcutsEntities.ModelEntity?,
        text: String,
        directive: String,
    ) async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw ShortcutError.emptyMessage }

        let response = try await InferenceIntentHandler.execute(
            model: model,
            message: trimmed,
            image: nil,
            audio: nil,
            options: .init(
                allowsImages: false,
                systemPromptMode: .isolated(directive),
            ),
        )
        return .result(value: response, dialog: IntentDialog(.init(stringLiteral: response)))
    }
}
