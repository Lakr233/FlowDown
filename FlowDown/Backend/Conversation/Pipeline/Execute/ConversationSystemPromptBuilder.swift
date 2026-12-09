//
//  ConversationSystemPromptBuilder.swift
//  FlowDown
//
//  Created by GPT-5 Codex on 4/12/26.
//

import ChatClientKit
import Foundation

/// Adds the per-request prompt parts around the stored history.
///
/// Providers cache a request by its prefix, so every part stays immutable once
/// emitted:
///
/// 1. Fixed leading system messages (inserted right after the stored system
///    messages, ahead of the history):
///    - Runtime system info (model name and user locale), when enabled.
///    - Tool guidance, when the turn may execute tools.
/// 2. Per-message timestamp: each newly sent user message freezes its
///    minute-precision sent timestamp in `Message.metadata`. For
///    ``ContextPlacement/finalUserMessage`` providers, that frozen timestamp
///    leads every user message that carries one (both replayed history and the
///    current turn) inside a `<context>` block, so Turn 1's entire prefix
///    stays byte-for-byte identical on subsequent turns and across multi-round
///    tool loops. Legacy user messages without a stored timestamp replay
///    untouched.
///
/// Apple Intelligence (on device and Cloud) rebuilds its session for every
/// request and folds all system messages into its instructions, so it gets
/// both the runtime info and the current minute-precision timestamp as system
/// messages instead (``ContextPlacement/systemMessages``).
enum ConversationSystemPromptBuilder {
    enum ContextPlacement {
        /// Leading `<context>` block on user messages carrying a frozen timestamp.
        case finalUserMessage
        /// Separate system messages after the stored leading system messages.
        case systemMessages
    }

    static func contextPlacement(for modelID: ModelManager.ModelIdentifier) -> ContextPlacement {
        if #available(iOS 26.0, macCatalyst 26.0, *), modelID == AppleIntelligenceModel.shared.modelIdentifier {
            return .systemMessages
        }
        // Private Cloud Compute uses the same per-request session.
        if modelID == PrivateCloudComputeCenter.modelIdentifier {
            return .systemMessages
        }
        return .finalUserMessage
    }

    struct Input {
        let userText: String
        let modelName: String
        let modelWillExecuteTools: Bool
        var userMessageTimestamp: String?
        var contextPlacement: ContextPlacement = .finalUserMessage
    }

    struct Dependencies {
        /// Fixed runtime info (model name and user locale) placed in the
        /// leading system messages. Nil when dynamic system info is disabled.
        let runtimeSystemInfoProvider: ((String) -> String)?
        /// Formats a user message's frozen minute-precision timestamp for the
        /// model. Nil when dynamic system info is disabled.
        let messageTimestampProvider: ((String) -> String)?

        init(
            runtimeSystemInfoProvider: ((String) -> String)?,
            messageTimestampProvider: ((String) -> String)? = nil,
        ) {
            self.runtimeSystemInfoProvider = runtimeSystemInfoProvider
            self.messageTimestampProvider = messageTimestampProvider
        }

        static func live() -> Dependencies {
            guard ModelManager.shared.includeDynamicSystemInfo else {
                return .init(runtimeSystemInfoProvider: nil, messageTimestampProvider: nil)
            }
            return .init(
                runtimeSystemInfoProvider: { modelName in
                    runtimeSystemInfo(modelName: modelName)
                },
                messageTimestampProvider: { timestamp in
                    messageTimestampContext(timestamp)
                },
            )
        }
    }

    static func runtimeSystemInfo(
        modelName: String,
        localeIdentifier: String = Locale.current.identifier,
    ) -> String {
        String(localized:
            """
            Current context:
            Your Name: \(modelName)
            User Locale: \(localeIdentifier)
            """)
    }

    static func messageTimestampContext(_ timestamp: String) -> String {
        String(localized: "Current Time: \(timestamp)")
    }

    static let contextSectionOpening = "<context>"
    static let contextSectionClosing = "</context>"

    /// Formats a user message's text with its optional frozen timestamp.
    /// Shared by historical replay and the current turn so both emit identical bytes.
    static func userMessageText(
        _ text: String,
        timestamp: String?,
        timestampFormatter: ((String) -> String)? = { messageTimestampContext($0) },
    ) -> String {
        guard let timestamp = timestamp?.trimmingCharacters(in: .whitespacesAndNewlines),
              !timestamp.isEmpty,
              let timestampFormatter
        else {
            return text
        }
        let formatted = timestampFormatter(timestamp).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !formatted.isEmpty else { return text }
        return contextSection([formatted]) + "\n\n" + text
    }

    /// Removes a leading `<context>...</context>\n\n` block from user text when present.
    static func strippingContextSection(from text: String) -> String {
        let closing = contextSectionClosing + "\n\n"
        guard text.hasPrefix(contextSectionOpening),
              let end = text.range(of: closing)
        else {
            return text
        }
        return String(text[end.upperBound...])
    }

    static func appendMessages(
        to requestMessages: inout [ChatRequestBody.Message],
        input: Input,
        dependencies: Dependencies,
    ) async {
        // Fixed leading system blocks.
        var fixedBlocks: [String] = []
        if let runtimeSystemInfoProvider = dependencies.runtimeSystemInfoProvider {
            let runtimeContent = runtimeSystemInfoProvider(input.modelName)
            if !runtimeContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                fixedBlocks.append(runtimeContent)
            }
        }
        if input.modelWillExecuteTools {
            fixedBlocks.append(toolGuidance)
        }

        // Per-message minute-precision timestamp.
        let timestampBlock: String? = {
            guard let timestamp = input.userMessageTimestamp?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !timestamp.isEmpty,
                  let messageTimestampProvider = dependencies.messageTimestampProvider
            else {
                return nil
            }
            let formatted = messageTimestampProvider(timestamp).trimmingCharacters(in: .whitespacesAndNewlines)
            return formatted.isEmpty ? nil : formatted
        }()

        var systemMessages = fixedBlocks.map { ChatRequestBody.Message.system(content: .text($0)) }
        let userMessage: ChatRequestBody.Message
        switch input.contextPlacement {
        case .systemMessages:
            if let timestampBlock {
                systemMessages.append(.system(content: .text(timestampBlock)))
            }
            userMessage = .user(content: .text(input.userText))
        case .finalUserMessage:
            // Attachments travel as their own messages before this one, so
            // the final message is text only. A single string keeps it
            // acceptable to servers that reject array content for text.
            let text = userMessageText(
                input.userText,
                timestamp: input.userMessageTimestamp,
                timestampFormatter: dependencies.messageTimestampProvider,
            )
            userMessage = .user(content: .text(text))
        }

        let leadingSystemCount = requestMessages.prefix { message in
            if case .system = message { return true }
            return false
        }.count
        requestMessages.insert(contentsOf: systemMessages, at: leadingSystemCount)
        requestMessages.append(userMessage)
    }

    static func contextSection(_ blocks: [String]) -> String {
        [
            contextSectionOpening,
            blocks.joined(separator: "\n\n"),
            contextSectionClosing,
        ].joined(separator: "\n")
    }

    static var toolGuidance: String {
        String(localized:
            """
            Use the provided tools when they fit the user's request. Don't look up what is already given or easily inferred.
            """)
    }
}
