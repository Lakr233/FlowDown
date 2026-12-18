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
    static func convertToLlm(capabilities: Set<ModelCapabilities>) -> ConvertToLlmHook {
        let preservesThinking = capabilities.contains(.preservedThinking)
        return { messages in apply(await replacingGeneratedImages(messages, capabilities: capabilities), preservesThinking: preservesThinking) }
    }

    /// The passes in today's order: failed turns as their rows are sent, adjacent assistants merged, a result for every
    /// call, and thinking removed for a model that does not take it back.
    static func apply(_ messages: [KWWKAI.Message], preservesThinking: Bool) -> [KWWKAI.Message] {
        let sent = ensuringToolResults(mergingAdjacentAssistants(rewritingFailedTurns(messages)))
        return preservesThinking ? sent : strippingThinking(sent)
    }

    /// The images a model generated (`AssistantBlock.image`, yellowplushq/kwwk#392) in a live transcript (a reply that
    /// called tools, followed up in the same run), sent as the file the session writes sends them after the reply
    /// (`KWWKGeneratedImages`): out of the reply, which says "Received an image" when it brought no text, and each image
    /// kept in its holder's messages after the reply's results, as `KWWKProjectionBridge` sends the holder record. So the
    /// request the next turn builds from the file starts with this one (and kwwk's "(generated image omitted)" never goes
    /// out). Today's follow-up in the same turn leaves the holders out (they reach the model from the next turn on). The
    /// context cut (`KWWKContextTrim.transform`, which kwwk runs before this hook) has put them in place already, so its
    /// estimate counts them; a transcript whose replies hold no image goes through untouched.
    static func replacingGeneratedImages(_ messages: [KWWKAI.Message], capabilities: Set<ModelCapabilities>) async -> [KWWKAI.Message] {
        guard messages.contains(where: { if case let .assistant(turn) = $0 { turn.content.contains(where: isImage) } else { false } }) else { return messages }
        var result: [KWWKAI.Message] = []
        var holders: [KWWKAI.Message] = []
        for message in messages {
            if case .toolResult = message {
                result.append(message)
                continue
            }
            result += holders
            holders = []
            guard case var .assistant(turn) = message, turn.content.contains(where: isImage) else {
                result.append(message)
                continue
            }
            let stored = KWWKGeneratedImages.images(of: turn.content).compactMap(KWWKGeneratedImages.stored)
            turn.content.removeAll(where: isImage)
            let failed = turn.stopReason == .error || turn.stopReason == .aborted
            if !stored.isEmpty, !failed, text(of: turn).isEmpty {
                // Where the session writes it (`FDConvSession.writeReply`): before the calls.
                let text = KWWKAI.AssistantBlock.text(KWWKAI.TextContent(text: KWWKGeneratedImages.replyText(count: stored.count)))
                turn.content.insert(text, at: turn.content.firstIndex { if case .toolCall = $0 { true } else { false } } ?? turn.content.endIndex)
            }
            result.append(.assistant(turn))
            holders = await KWWKGeneratedImages.holderMessages(stored, capabilities: capabilities, timestamp: turn.timestamp)
        }
        return result + holders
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
    static func strippingThinking(_ messages: [KWWKAI.Message]) -> [KWWKAI.Message] {
        messages.map { message in
            guard case var .assistant(turn) = message else { return message }
            turn.content.removeAll { if case .thinking = $0 { true } else { false } }
            return .assistant(turn)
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
