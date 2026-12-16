import ChatClientKit
import Foundation
import KWWKAI

/// Today's prompt cache reset hint (#497, `ConversationSession.prepareRequestForSending`) on the 6.0 path. The run's
/// stream function reduces each request to what a prompt cache depends on (`PromptCacheSnapshot`, read from the request
/// kwwk is about to send, as today's request messages give it) and compares it with the last request sent to a cloud
/// model in the conversation (`ConversationSession.lastSentRequest`, in memory). As today:
/// - a request that no longer starts with the last one writes one hint before its reply, with the reason
///   (`PromptCacheResetReason.hintText`), in place of the trim hint when the request also made a new cut;
/// - only cloud models are compared; a request to any other model is not, and leaves the last cloud request in place;
/// - the first request of a turn that sends the last user message again (Retry, Redo (Edit)) only has to keep the history
///   before that message;
/// - the first request after a launch has nothing to compare with.
enum KWWKPromptCache {
    /// The request as `PromptCacheSnapshot` reads it: kwwk's context without the cut's note (`contextCut` stands for it),
    /// as today's request messages; the earlier turns are the messages before the last user message.
    static func snapshot(
        _ context: KWWKAI.Context, model: (model: String, options: String), tools: [ChatRequestBody.Tool]?, contextCut: UUID?, preservesReasoning: Bool,
    ) -> PromptCacheSnapshot {
        let input: [KWWKAI.InputModality] = [.text, .image, .audio]
        let turnStart = context.messages.lastIndex { if case .user = $0 { true } else { false } } ?? context.messages.count
        let earlier = ChatServiceBridgeRequest.messages(
            KWWKAI.Context(systemPrompt: context.systemPrompt, messages: Array(context.messages[..<turnStart])), input: input, placement: .finalUserMessage,
        )
        let current = ChatServiceBridgeRequest.messages(KWWKAI.Context(messages: Array(context.messages[turnStart...])), input: input, placement: .finalUserMessage)
        return PromptCacheSnapshot(
            model: model.model, options: model.options, tools: ChatServiceBridgeRequest.tools(context.tools, definitions: tools), messages: earlier + current,
            noteIndex: nil, contextCut: contextCut, historyCount: earlier.filter { !$0.isSystemMessage }.count, preservesReasoning: preservesReasoning,
        )
    }
}
