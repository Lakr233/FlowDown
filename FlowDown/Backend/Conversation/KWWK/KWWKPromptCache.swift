import ChatClientKit
import Foundation
import KWWKAI

/// Prompt cache reset detection (#497, `ConversationSession.prepareRequestForSending`) on the 6.0 path. The run's
/// stream function reduces each request to what a prompt cache depends on (`PromptCacheSnapshot`, read from the request
/// kwwk is about to send) and compares it with the last request sent to a cloud model in the conversation
/// (`ConversationSession.lastSentRequest`, in memory):
/// - a request that no longer starts with the last one writes one hint before its reply, with the reason
///   (`PromptCacheResetReason.hintText`), except immediately after auto-compaction where the compacted prefix starts a
///   fresh baseline;
/// - only cloud models are compared; a request to any other model is not, and leaves the last cloud request in place;
/// - the first request of a turn that sends the last user message again (Retry, Redo (Edit)) only has to keep the history
///   before that message;
/// - the first request after a launch has nothing to compare with.
enum KWWKPromptCache {
    /// The request as `PromptCacheSnapshot` reads it: kwwk's context as request messages; the earlier turns are the
    /// messages before those of the user message the run answers. That message is one user message for each of its
    /// attachments, then one for its text (`turnUserMessages` in all): they all start the turn.
    static func snapshot(
        _ context: KWWKAI.Context, turnUserMessages: Int, model: (model: String, options: String), tools: [ChatRequestBody.Tool]?,
        preservesReasoning: Bool,
    ) -> PromptCacheSnapshot {
        let input: [KWWKAI.InputModality] = [.text, .image, .audio]
        let turnStart = turnStart(context.messages, turnUserMessages: turnUserMessages)
        let earlier = ChatServiceBridgeRequest.messages(
            KWWKAI.Context(systemPrompt: context.systemPrompt, messages: Array(context.messages[..<turnStart])), input: input, placement: .finalUserMessage,
        )
        let current = ChatServiceBridgeRequest.messages(KWWKAI.Context(messages: Array(context.messages[turnStart...])), input: input, placement: .finalUserMessage)
        return PromptCacheSnapshot(
            model: model.model, options: model.options, tools: ChatServiceBridgeRequest.tools(context.tools, definitions: tools), messages: earlier + current,
            historyCount: earlier.filter { !$0.isSystemMessage }.count, preservesReasoning: preservesReasoning,
        )
    }

    /// Where the turn starts in `messages`: at the `turnUserMessages`-th user message from the end; at the end when the
    /// turn has none.
    static func turnStart(_ messages: [KWWKAI.Message], turnUserMessages: Int) -> Int {
        guard turnUserMessages > 0 else { return messages.count }
        var found = 0
        for index in messages.indices.reversed() where isUser(messages[index]) {
            found += 1
            if found == turnUserMessages { return index }
        }
        return messages.startIndex
    }

    /// The user messages of the run's turn in the projection it starts from (`KWWKProjectionBridge.Output`): those after
    /// its first `historyCount` messages that are not system ones, the attachments and the text of the user message the
    /// run answers.
    static func turnUserMessages(_ messages: [KWWKAI.Message], historyCount: Int) -> Int {
        var history = 0
        var index = messages.startIndex
        while index < messages.endIndex, history < historyCount {
            if !KWWKContextPolicy.isSystem(messages[index]) { history += 1 }
            index += 1
        }
        return messages[index...].count(where: isUser)
    }

    static func isUser(_ message: KWWKAI.Message) -> Bool {
        if case let .user(user) = message { return user.source != .compaction }
        return false
    }
}
