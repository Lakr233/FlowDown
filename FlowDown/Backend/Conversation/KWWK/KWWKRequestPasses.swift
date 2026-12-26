import Foundation
import KWWKAgent
import KWWKAI
import Storage

/// FlowDown's `convertToLlm` for kwwk: what today's send path does to the history before it goes out (the session's
/// rows, then ChatClientKit's `prepareChatRequestBody` and `RequestSanitizer`), where kwwk would do something else or
/// nothing. Run on the bridge's messages and on a live `Agent`'s transcript alike.
enum KWWKRequestPasses {
    /// The text `RequestSanitizer.ensureToolResponses` sends for a call without a result.
    static let missingResultText = "."

    /// `AgentOptions.convertToLlm` for a model with `capabilities` (`.visual` for the generated images, `.preservedThinking`
    /// for thinking): the generated images of a live transcript as the file sends them, then the passes.
    static func convertToLlm(capabilities: Set<ModelCapabilities>, keepsSealedReasoning: Bool = false) -> ConvertToLlmHook {
        let preservesThinking = capabilities.contains(.preservedThinking)
        return { messages in
            apply(
                await replacingGeneratedImages(messages, capabilities: capabilities), preservesThinking: preservesThinking,
                keepsSealedReasoning: keepsSealedReasoning,
            )
        }
    }

    /// The passes in today's order: failed turns as their rows are sent, adjacent assistants merged, a result for every
    /// call, and thinking removed for a model that does not take it back, except sealed reasoning with `keepsSealedReasoning`.
    static func apply(_ messages: [KWWKAI.Message], preservesThinking: Bool, keepsSealedReasoning: Bool = false) -> [KWWKAI.Message] {
        let sent = ensuringToolResults(mergingAdjacentAssistants(rewritingFailedTurns(messages)))
        return preservesThinking ? sent : strippingThinking(sent, exceptSealed: keepsSealedReasoning)
    }

    /// Whether a thinking block carries sealed provider reasoning that must round-trip across tool calls:
    /// either a Responses API `reasoning` item with `encrypted_content`, or an OpenRouter `reasoning_details` array.
    /// Only the turn that is running has such blocks: the conversation file keeps the readable text alone.
    static func isSealedReasoning(_ thinking: KWWKAI.ThinkingContent) -> Bool {
        guard let signature = thinking.thinkingSignature else { return false }
        if signature.hasPrefix("{"),
           let item = (try? JSONSerialization.jsonObject(with: Data(signature.utf8))) as? [String: Any]
        {
            return item["type"] as? String == "reasoning" && (item["encrypted_content"] as? String)?.isEmpty == false
        }
        if signature.hasPrefix("["),
           let items = (try? JSONSerialization.jsonObject(with: Data(signature.utf8))) as? [[String: Any]],
           !items.isEmpty
        {
            return items.allSatisfy { item in
                guard let type = item["type"] as? String else { return false }
                return type == "reasoning.encrypted" || type == "reasoning.text" || type == "reasoning.summary"
            }
        }
        return false
    }

    /// Projects generated images (`AssistantBlock.image`, yellowplushq/kwwk#392) out of `.assistant` turns at request
    /// time only, matching `KWWKProjectionBridge` byte for byte:
    /// - strips `.image` blocks from `.assistant` turns without injecting placeholder text;
    /// - omits the `.assistant` turn when stripping images leaves it completely empty (unless it carries an error);
    /// - appends transient wire-only user image carrier messages after any following `.toolResult` messages when the
    ///   target model has `.visual` (and nothing when it does not).
    static func replacingGeneratedImages(_ messages: [KWWKAI.Message], capabilities: Set<ModelCapabilities>) async -> [KWWKAI.Message] {
        guard messages.contains(where: { if case let .assistant(turn) = $0 { turn.content.contains(where: isImage) } else { false } }) else { return messages }
        var result: [KWWKAI.Message] = []
        var carriers: [KWWKAI.Message] = []
        for message in messages {
            if case .toolResult = message {
                result.append(message)
                continue
            }
            result += carriers
            carriers = []
            guard case var .assistant(turn) = message, turn.content.contains(where: isImage) else {
                result.append(message)
                continue
            }
            let stored = KWWKGeneratedImages.images(of: turn.content).compactMap(KWWKGeneratedImages.stored)
            turn.content.removeAll(where: isImage)
            let hasError = (turn.stopReason == .error || turn.stopReason == .aborted) && turn.errorMessage?.nilIfEmpty != nil
            if !turn.content.isEmpty || hasError {
                result.append(.assistant(turn))
            }
            carriers = await KWWKGeneratedImages.carrierMessages(stored, capabilities: capabilities, timestamp: turn.timestamp)
        }
        return result + carriers
    }

    /// A turn that ended in error or abort goes out as the reply today's row holds (its text, which carries the error
    /// document), instead of being dropped by kwwk's `TransformMessages.repairToolFlow`. A turn with no text gets the
    /// error document the session writes for a failed reply (`ReplyErrorDocument`).
    static func rewritingFailedTurns(_ messages: [KWWKAI.Message]) -> [KWWKAI.Message] {
        messages.map { message in
            guard case var .assistant(turn) = message, turn.stopReason == .error || turn.stopReason == .aborted else { return message }
            if text(of: turn).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let error = turn.errorMessage?.nilIfEmpty {
                turn.content.append(.text(KWWKAI.TextContent(text: ReplyErrorDocument.document(for: error))))
            }
            turn.stopReason = calls(of: turn).isEmpty ? .stop : .toolUse
            turn.errorMessage = nil
            turn.failure = nil
            return .assistant(turn)
        }
    }

    /// `ChatRequest.mergeAssistantMessages`, which `prepareChatRequestBody` runs on every request: texts joined with a
    /// blank line, the reasoning with a newline (the right side only when it is not blank), the calls appended.
    static func mergingAdjacentAssistants(_ messages: [KWWKAI.Message]) -> [KWWKAI.Message] {
        var result: [KWWKAI.Message] = []
        for message in messages {
            guard case let .assistant(right) = message, case var .assistant(left)? = result.last else {
                result.append(message)
                continue
            }
            let leftThinking = thinking(of: left)
            let rightThinking = thinking(of: right)
            let reasoning: String? = if let rightReasoning = rightThinking?.text, !rightReasoning.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                leftThinking.flatMap { $0.text.isEmpty ? nil : "\($0.text)\n\(rightReasoning)" } ?? rightReasoning
            } else {
                leftThinking?.text
            }
            let signature = rightThinking?.signature ?? leftThinking?.signature
            let leftText = textBlocks(of: left).isEmpty ? nil : text(of: left)
            let rightText = textBlocks(of: right).isEmpty ? nil : text(of: right)
            let merged: String? = if let leftText, let rightText {
                [leftText, rightText].filter { !$0.isEmpty }.joined(separator: "\n\n")
            } else {
                leftText ?? rightText
            }
            let rightCalls = calls(of: right)
            var content: [KWWKAI.AssistantBlock] = []
            if let reasoning { content.append(.thinking(KWWKAI.ThinkingContent(thinking: reasoning, thinkingSignature: signature))) }
            if let merged { content.append(.text(KWWKAI.TextContent(text: merged))) }
            content += (calls(of: left) + rightCalls).map(KWWKAI.AssistantBlock.toolCall)
            left.content = content
            if !rightCalls.isEmpty { left.stopReason = .toolUse }
            result[result.count - 1] = .assistant(left)
        }
        return result
    }

    /// `RequestSanitizer.ensureToolResponses`: a call whose id has no result anywhere in the request gets a "." result
    /// right after its assistant, where kwwk would add "No result provided" after the other results.
    static func ensuringToolResults(_ messages: [KWWKAI.Message]) -> [KWWKAI.Message] {
        var answered: Set<String> = []
        for message in messages {
            if case let .toolResult(result) = message { answered.insert(result.toolCallId) }
        }
        var inserted: Set<String> = []
        var result: [KWWKAI.Message] = []
        for message in messages {
            result.append(message)
            guard case let .assistant(turn) = message else { continue }
            for call in calls(of: turn) where !answered.contains(call.id) && inserted.insert(call.id).inserted {
                result.append(.toolResult(KWWKAI.ToolResultMessage(
                    toolCallId: call.id, toolName: call.name, content: [.text(KWWKAI.TextContent(text: missingResultText))], timestamp: turn.timestamp,
                )))
            }
        }
        return result
    }

    /// Today sends reasoning back only to a model with `.preservedThinking`; kwwk sends every signed thinking block.
    /// An assistant turn that held only thinking (for example, thinking + generated images with no text) is omitted once
    /// thinking is stripped so no empty assistant message goes out on the wire.
    static func strippingThinking(_ messages: [KWWKAI.Message], exceptSealed: Bool = false) -> [KWWKAI.Message] {
        func isStripped(_ block: KWWKAI.AssistantBlock) -> Bool {
            guard case let .thinking(thinking) = block else { return false }
            return !(exceptSealed && isSealedReasoning(thinking))
        }
        return messages.compactMap { message in
            guard case var .assistant(turn) = message else { return message }
            guard turn.content.contains(where: isStripped) else { return message }
            turn.content.removeAll(where: isStripped)
            return turn.content.isEmpty ? nil : .assistant(turn)
        }
    }

    // MARK: Blocks

    private static func textBlocks(of turn: KWWKAI.AssistantMessage) -> [KWWKAI.TextContent] {
        turn.content.compactMap { if case let .text(text) = $0 { text } else { nil } }
    }

    private static func text(of turn: KWWKAI.AssistantMessage) -> String {
        textBlocks(of: turn).map(\.text).joined()
    }

    /// The reasoning as kwwk sends it (thinking blocks joined with a newline) and the first signature.
    private static func thinking(of turn: KWWKAI.AssistantMessage) -> (text: String, signature: String?)? {
        let blocks = turn.content.compactMap { if case let .thinking(thinking) = $0 { thinking } else { nil } }
        guard !blocks.isEmpty else { return nil }
        return (blocks.map(\.thinking).joined(separator: "\n"), blocks.compactMap(\.thinkingSignature).first { !$0.isEmpty })
    }

    private static func calls(of turn: KWWKAI.AssistantMessage) -> [KWWKAI.ToolCall] {
        turn.content.compactMap { if case let .toolCall(call) = $0 { call } else { nil } }
    }

    private static func isImage(_ block: KWWKAI.AssistantBlock) -> Bool {
        if case .image = block { true } else { false }
    }
}
