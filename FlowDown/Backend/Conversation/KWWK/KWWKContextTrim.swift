import ChatClientKit
import CryptoKit
import Foundation
import KWWKAgent
import KWWKAI
import Storage

/// Today's context cut (`ConversationSession.trimmedRequest`, `applying`, `makeContextCut`) on the 6.0 path. kwwk runs it
/// before every request of a run (`AgentOptions.transformContext`, on kwwk's messages before FlowDown's `convertToLlm`),
/// and the run's stream function adds the cut's note after the system prompt (`systemPrompt(_:)`). As today:
/// - only the earlier turns can be left out (`historyCount`: the non-system messages before those of the user message the
///   run answers, its attachments included, `KWWKProjectionBridge.Output.historyCount`), oldest first, until the
///   estimate is about 70% of the context length (`ContextCut.targetRatio`), never leaving a tool result first;
/// - the note lists the first line of what was left out (`ContextCut.notePrefix`), when it fits;
/// - a cut is kept per model and context length in the session's memory (`ConversationSession.contextCuts`, `ContextCut.key`)
///   and reused as it is while a request fits with it, so the requests after it keep its prefix;
/// - a request that makes a new cut writes the hint "Some messages have been removed to fit the model context length.";
/// - a request that does not fit with nothing left to cut fails the turn with today's error (`overflowError`) when it is
///   the first of the turn, and goes out whole after tool calls (`Request.overflow`, thrown by the run's stream function);
/// - the hint is written by the run's stream function, which compares the request with the last one sent first (today's
///   prompt cache reset hint replaces it, `KWWKPromptCache`).
///
/// The estimate is today's, on the request messages today builds: whether a request fits is
/// `calculateEstimateTokensUsingCommonEncoder` on the whole list (each system part its own system message, the cut's
/// note after them, then each message as today's request shape gives it, `ChatServiceBridgeRequest`) with the tools, as
/// `trimmedRequest` decides; where to cut sums each message counted once, as `makeContextCut` does. Off the main thread.
/// So for the same conversation and model both paths send, cut or fail alike (commit 7 retest, A4). The messages are
/// shaped for the model's context placement (review of commit 8, L6): with `.systemMessages` (Apple Intelligence,
/// Private Cloud Compute) a user message goes without the context it was written with, and the last one's goes in a
/// system message of its own, as today's request for those models holds them (`appendMessages`).
///
/// The images a reply of the run generated are counted where the request sends them (Ato 5706, item 2): the hook puts
/// them in their holders after the reply's results first (`KWWKRequestPasses.replacingGeneratedImages`, which
/// `convertToLlm` then finds nothing left for), so the follow-up after tool calls is estimated with each holder's image
/// as today counts an image of a user message (a model with `.visual`; none is sent to one without) and its text. Today's
/// follow-up sends no holders, so there is nothing of them to count there; from the next turn on both count them alike.
final class KWWKContextTrim: @unchecked Sendable {
    /// What the hook decided for the request about to go out: the cut it goes with, whether the request made it, and
    /// whether it is the first request of a turn that does not fit with nothing left to cut (it then fails).
    struct Request: Sendable {
        var cutId: UUID?
        var made = false
        var overflow = false
        /// Whether the request answers tool calls, read from the transcript before the holders of generated images go
        /// after the results (`followsToolCalls`): the request then does not resend the turn (today's
        /// `isImmediateFollowUpAfterToolCall`), with or without images (step 3, commit 3.5; the images fix's open point).
        var followsToolCalls = false
    }

    /// Today's error for a first request that does not fit with nothing left to cut (`trimmedRequest`), never asked again.
    static var overflowError: ProviderFailure {
        ProviderFailure(message: NSError(domain: String(localized: "Inference Service"), code: 1).localizedDescription, shouldRetry: false)
    }

    let contextLength: Int
    let preservesThinking: Bool
    let historyCount: Int
    /// Where the context a user message was written with goes (`ConversationSystemPromptBuilder.contextPlacement`).
    let placement: ConversationSystemPromptBuilder.ContextPlacement
    /// The system prompt's parts, each a system message of today's request (`KWWKProjectionBridge.Output.systemParts`).
    let systemParts: [String]
    let tools: [ChatRequestBody.Tool]
    /// The model's capabilities: whether the holders of the images a reply generated send their image (`.visual`).
    let capabilities: Set<ModelCapabilities>
    /// Told of the cut each request goes out with (nil: none), to keep it for the next run.
    let onCut: @Sendable (ContextCut?) async -> Void

    private let lock = NSLock()
    private var cut: ContextCut?
    private var pending: Request?
    /// `Request.followsToolCalls` of the last request the hook saw: kwwk asking again for it keeps it.
    private var follows = false

    init(
        contextLength: Int, preservesThinking: Bool, historyCount: Int, systemParts: [String], tools: [ChatRequestBody.Tool],
        placement: ConversationSystemPromptBuilder.ContextPlacement = .finalUserMessage, capabilities: Set<ModelCapabilities> = [],
        reusing cut: ContextCut?, onCut: @escaping @Sendable (ContextCut?) async -> Void,
    ) {
        self.contextLength = contextLength
        self.preservesThinking = preservesThinking
        self.historyCount = max(0, historyCount)
        self.placement = placement
        self.systemParts = systemParts
        self.tools = tools
        self.capabilities = capabilities
        self.cut = cut
        self.onCut = onCut
    }

    /// The hook kwwk runs before a request: the messages as the request sends them without the cut's, the cut kept for
    /// the next request. The generated images of a reply go in their holders after its results first, so the estimate
    /// counts them as they are sent (only for a model with `.visual`); a transcript without them is left as it is. A first
    /// request of a turn that does not fit with nothing left to cut goes on as it is, marked to fail (`takeRequest`).
    func transform(_ messages: [KWWKAI.Message]) async -> [KWWKAI.Message] {
        // Read before the holders, which go after the results.
        let followsToolCalls = Self.followsToolCalls(messages)
        let sent = await KWWKRequestPasses.replacingGeneratedImages(messages, capabilities: capabilities)
        let previous = lock.withLock { cut }
        let result = await Task.detached(priority: .userInitiated) { [self] in trimmed(sent, reusing: previous) }.value
        if result.overflow {
            // A follow-up after tool calls still goes out whole.
            if !followsToolCalls {
                Logger.model.errorFile("[KWWK] the first request of the turn does not fit and nothing can be left out: the turn fails")
                lock.withLock {
                    pending = Request(cutId: previous?.id, overflow: true)
                    follows = false
                }
                return messages
            }
            Logger.model.errorFile("[KWWK] a request after tool calls does not fit and nothing can be left out: sent whole")
        }
        let made = result.cut.map { $0.id != previous?.id } ?? false
        lock.withLock {
            cut = result.cut
            pending = Request(cutId: result.cut?.id, made: made, followsToolCalls: followsToolCalls)
            follows = followsToolCalls
        }
        if made, let cut = result.cut {
            Logger.model.infoFile("[KWWK] context cut: left out \(cut.evictedCount) messages, note \(cut.note == nil ? "skipped" : "added")")
        }
        await onCut(result.cut)
        return result.messages
    }

    /// What `transform` decided for the request about to go out, once: kwwk asking again for the same request (it runs
    /// the hook once per request, the stream function once per attempt) gets the cut it goes with and nothing made.
    func takeRequest() -> Request {
        lock.withLock {
            defer { pending = nil }
            return pending ?? Request(cutId: cut?.id, followsToolCalls: follows)
        }
    }

    /// Whether the request answers tool calls (its last message other than a system one is a tool result): one that does
    /// not fit then goes out whole, as today.
    static func followsToolCalls(_ messages: [KWWKAI.Message]) -> Bool {
        messages.last { !isSystem($0) }.map(isToolResult) ?? false
    }

    /// The system prompt a request goes out with: the cut's note after it, as today's note follows the system messages
    /// (`RequestSanitizer` joins system messages with a blank line).
    func systemPrompt(_ prompt: String?) -> String? {
        guard let note = lock.withLock({ cut.flatMap { Self.text(of: $0.note) } }) else { return prompt }
        guard let prompt = prompt?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty else { return note }
        return prompt + "\n\n" + note
    }

    /// Today's `trimmedRequest`: reuses `cut` while the request fits with it; otherwise cuts again from the whole list, or
    /// sends it whole when it fits. `overflow` when it does not fit and nothing can be left out (today: the first request
    /// of a turn fails, one after tool calls goes out whole).
    func trimmed(_ messages: [KWWKAI.Message], reusing cut: ContextCut?) -> (messages: [KWWKAI.Message], cut: ContextCut?, overflow: Bool) {
        assert(!Thread.isMainThread)
        if let cut, let kept = applying(cut, to: messages), estimate(kept.messages, note: cut.note) <= contextLength { return (kept.messages, cut, false) }
        let estimated = estimate(messages, note: nil)
        guard estimated > contextLength else { return (messages, nil, false) }
        let costs = messages.map(cost)
        let base = toolsCost + systemParts.map(cost(ofSystem:)).reduce(0, +) + movedContextCost(messages)
        guard let fresh = makeCut(messages, costs: costs, base: base), let kept = applying(fresh, to: messages) else {
            Logger.model.errorFile("[KWWK] unable to remove any more messages, estimated token count: \(estimated)")
            return (messages, nil, true)
        }
        return (kept.messages, fresh, false)
    }

    /// Today's `applying`: leaves out the first `evictedCount` non-system messages when they are still the ones the cut
    /// was made from, all from earlier turns, and the first message kept is not a tool result.
    func applying(_ cut: ContextCut, to messages: [KWWKAI.Message]) -> (messages: [KWWKAI.Message], keptIndices: Set<Int>)? {
        guard cut.evictedCount <= historyCount else { return nil }
        var kept: [KWWKAI.Message] = []
        var keptIndices: Set<Int> = []
        var evicted: [KWWKAI.Message] = []
        for (index, message) in messages.enumerated() {
            if evicted.count < cut.evictedCount, !Self.isSystem(message) {
                evicted.append(message)
            } else {
                kept.append(message)
                keptIndices.insert(index)
            }
        }
        guard evicted.count == cut.evictedCount, let first = kept.first(where: { !Self.isSystem($0) }), !Self.isToolResult(first),
              Self.digest(evicted) == cut.evictedDigest
        else { return nil }
        return (kept, keptIndices)
    }

    /// Today's `makeContextCut`: leaves out the oldest messages of earlier turns until the estimate is about 70% of the
    /// context, and a tool result with its call; the note lists the first line of each, within a tenth of the context, when
    /// the request still fits with it. Nil when nothing can be left out.
    func makeCut(_ messages: [KWWKAI.Message], costs: [Int], base: Int) -> ContextCut? {
        let target = Int(Double(contextLength) * ContextCut.targetRatio)
        var total = base + costs.reduce(0, +)
        let history = Array(messages.indices.filter { !Self.isSystem(messages[$0]) }.prefix(historyCount))
        var evictedCount = 0
        while evictedCount < history.count, total > target || Self.isToolResult(messages[history[evictedCount]]) {
            total -= costs[history[evictedCount]]
            evictedCount += 1
        }
        guard evictedCount > 0 else { return nil }
        if total > contextLength { Logger.model.infoFile("[KWWK] the current turn alone is over the context length (\(total) > \(contextLength)), sending it whole") }
        let evicted = history.prefix(evictedCount).map { messages[$0] }
        let summaryBudget = contextLength / 10
        var lines: [String] = []
        var used = 0
        for message in evicted {
            let (role, text) = Self.summaryLine(message)
            guard !text.isEmpty else { continue }
            let line = "\(role): \(text)"
            let lineCost = cost(ofSystem: line)
            guard used + lineCost <= summaryBudget else { continue }
            lines.append(line)
            used += lineCost
        }
        var note: ChatRequestBody.Message?
        if !lines.isEmpty {
            let text = ContextCut.notePrefix + lines.joined(separator: "\n")
            if total + cost(ofSystem: text) <= contextLength { note = .system(content: .text(text)) }
        }
        return ContextCut(evictedCount: evictedCount, evictedDigest: Self.digest(evicted), note: note)
    }

    // MARK: Estimate

    private let digestEncoder = CommonTokenEncoder.digestEncoder()

    /// Today's estimate of a request (`trimmedRequest`'s `estimate`): its messages as today's list holds them, the system
    /// parts first, then the cut's note, then the rest, with the tools.
    func estimate(_ messages: [KWWKAI.Message], note: ChatRequestBody.Message?) -> Int {
        var request = systemParts.map { ChatRequestBody.Message.system(content: .text($0)) }
        if let note { request.append(note) }
        request += ChatServiceBridgeRequest.messages(
            KWWKAI.Context(messages: KWWKRequestPasses.rewritingFailedTurns(messages)), input: [.text, .image, .audio], placement: placement,
        )
        return ModelManager.shared.calculateEstimateTokensUsingCommonEncoder(input: request, tools: tools, includingReasoning: preservesThinking)
    }

    private var toolsCost: Int {
        tools.isEmpty ? 0 : ModelManager.shared.calculateEstimateTokensUsingCommonEncoder(input: [], tools: tools, includingReasoning: preservesThinking)
    }

    /// A message as today's estimate counts it: as the request messages it goes out as (a failed reply as its row is
    /// sent), each counted once. With `.systemMessages` a user message goes without its context; the last one's system
    /// message is counted apart (`movedContextCost`).
    func cost(_ message: KWWKAI.Message) -> Int {
        let sent = ChatServiceBridgeRequest.messages(
            KWWKAI.Context(messages: KWWKRequestPasses.rewritingFailedTurns([message])), input: [.text, .image, .audio], placement: placement,
        ).filter { !$0.isSystemMessage }
        return sent.reduce(0) { $0 + ModelManager.shared.estimateTokensUsingCommonEncoder(message: $1, includingReasoning: preservesThinking, digestEncoder: digestEncoder) }
    }

    /// With `.systemMessages`, the system message the last user message's context goes in, counted with the system
    /// parts: it is never left out. Nothing with `.finalUserMessage`.
    func movedContextCost(_ messages: [KWWKAI.Message]) -> Int {
        guard placement == .systemMessages else { return 0 }
        let sent = ChatServiceBridgeRequest.messages(
            KWWKAI.Context(messages: KWWKRequestPasses.rewritingFailedTurns(messages)), input: [.text, .image, .audio], placement: placement,
        ).filter(\.isSystemMessage)
        return sent.reduce(0) { $0 + ModelManager.shared.estimateTokensUsingCommonEncoder(message: $1, includingReasoning: preservesThinking, digestEncoder: digestEncoder) }
    }

    func cost(ofSystem text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        return ModelManager.shared.estimateTokensUsingCommonEncoder(message: .system(content: .text(text)), includingReasoning: preservesThinking, digestEncoder: digestEncoder)
    }

    // MARK: Helpers

    static func isSystem(_ message: KWWKAI.Message) -> Bool {
        if case .system = message { return true }
        return false
    }

    static func isToolResult(_ message: KWWKAI.Message) -> Bool {
        if case .toolResult = message { return true }
        return false
    }

    static func text(of note: ChatRequestBody.Message?) -> String? {
        guard case let .system(content, _)? = note else { return nil }
        switch content {
        case let .text(text): return text
        case let .parts(parts): return parts.joined(separator: "\n")
        }
    }

    static func digest(_ messages: [KWWKAI.Message]) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return Data(SHA256.hash(data: (try? encoder.encode(messages)) ?? Data()))
    }

    /// Today's `summaryLine`: the role and the first line of the text (a user message without its context section).
    static func summaryLine(_ message: KWWKAI.Message) -> (String, String) {
        func firstLine(_ text: String) -> String {
            text.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty } ?? ""
        }
        switch message {
        case let .user(user):
            var text = user.content.compactMap { block -> String? in
                if case let .text(text) = block { return text.text }
                return nil
            }.joined()
            let closing = ConversationSystemPromptBuilder.contextSectionClosing
            if text.hasPrefix(ConversationSystemPromptBuilder.contextSectionOpening), let end = text.range(of: closing) { text = String(text[end.upperBound...]) }
            return ("user", firstLine(text))
        case let .assistant(reply):
            return ("assistant", firstLine(FDConvSession.text(of: reply.content)))
        case let .toolResult(result):
            return ("tool", firstLine(FDConvSession.text(of: result.content)))
        case .system:
            return ("system", "")
        }
    }
}
