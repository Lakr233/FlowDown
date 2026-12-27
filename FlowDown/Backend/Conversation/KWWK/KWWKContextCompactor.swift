import ChatClientKit
import Foundation
import KWWKAgent
import KWWKAI
import Storage

/// Drives FlowDown's two-node auto-compaction (`min(80%, 400k)`) and 100% context-overflow enforcement
/// directly via `AgentContextCompactor.compactContext(...)` while keeping `AgentOptions.compaction = nil`.
final class KWWKContextCompactor: @unchecked Sendable {
    struct RequestState: Sendable {
        var overflow = false
        var cancelled = false
        var followsToolCalls = false
    }

    struct ProjectionSnapshot: @unchecked Sendable {
        let output: KWWKProjectionBridge.Output
        let path: [ConversationEntry]
        let rawProjection: ConversationTree.Projection
    }

    private enum CompactionOutcome {
        case compacted(KWWKProjectionBridge.Output)
        case skipped
    }

    let model: KWWKAI.Model
    let modelID: ModelManager.ModelIdentifier
    let contextLimit: Int
    let capabilities: Set<ModelCapabilities>
    let placement: ConversationSystemPromptBuilder.ContextPlacement
    let tools: [ChatRequestBody.Tool]
    let summaryReasoning: ReasoningLevel?
    let compactionStreamFn: StreamFn
    let setCompactingActivity: @MainActor (Bool) -> Void
    let currentProjection: @Sendable () async -> ProjectionSnapshot
    let persistCompaction: @MainActor (FDConvStore.Record) async throws -> Void

    private let lock = NSLock()
    private var systemPrompt: String
    private var systemParts: [String]
    private var lastPostCompactionUsage: (messageIndex: Int, usage: PIUsage)?
    private var initialMessageCount: Int
    private var failedPrefixDigests: Set<Data> = []
    private var compactedBase: (sourceCount: Int, replacementMessages: [KWWKAI.Message])?
    private var handledFirstTurn = false
    private var pendingRequest: RequestState?
    private var lastFollowsToolCalls = false

    private var preservesThinking: Bool { capabilities.contains(.preservedThinking) }

    /// Thread-safe snapshot of the active system prompt (reflecting Node 1 and Node 2 compactions).
    var currentSystemPrompt: String {
        lock.withLock { systemPrompt }
    }

    init(
        model: KWWKAI.Model,
        modelID: ModelManager.ModelIdentifier,
        contextLimit: Int,
        capabilities: Set<ModelCapabilities>,
        placement: ConversationSystemPromptBuilder.ContextPlacement,
        tools: [ChatRequestBody.Tool],
        summaryReasoning: ReasoningLevel?,
        compactionStreamFn: @escaping StreamFn,
        initialOutput: KWWKProjectionBridge.Output,
        setCompactingActivity: @escaping @MainActor (Bool) -> Void,
        currentProjection: @escaping @Sendable () async -> ProjectionSnapshot,
        persistCompaction: @escaping @MainActor (FDConvStore.Record) async throws -> Void,
    ) {
        self.model = model
        self.modelID = modelID
        self.contextLimit = contextLimit
        self.capabilities = capabilities
        self.placement = placement
        self.tools = tools
        self.summaryReasoning = summaryReasoning
        self.compactionStreamFn = compactionStreamFn
        systemPrompt = initialOutput.systemPrompt
        systemParts = initialOutput.systemParts
        lastPostCompactionUsage = initialOutput.lastPostCompactionUsage
        initialMessageCount = initialOutput.messages.count
        self.setCompactingActivity = setCompactingActivity
        self.currentProjection = currentProjection
        self.persistCompaction = persistCompaction
    }

    // MARK: Node 1 (Before First Model Request)

    /// Evaluates context usage before the turn's first model request:
    /// fast-fails when the irreducible current turn alone exceeds 100%, auto-compacts at `min(80%, 400k)` when
    /// compressible history exists, and enforces the final 100% hard gate.
    func prepareBeforeFirstRequest(initialOutput: KWWKProjectionBridge.Output) async throws -> KWWKProjectionBridge.Output {
        let rawMessages = initialOutput.messages
        let entryIDs = initialOutput.entryIDs
        let usageInfo = initialOutput.lastPostCompactionUsage
        let parts = initialOutput.systemParts
        let prompt = initialOutput.systemPrompt
        let followsToolCalls = KWWKContextPolicy.followsToolCalls(rawMessages)
        let sent = await KWWKRequestPasses.replacingGeneratedImages(rawMessages, capabilities: capabilities)

        let metrics = await measureMetrics(
            rawMessages: rawMessages,
            sentMessages: sent,
            systemParts: parts,
            followsToolCalls: followsToolCalls,
            liveUsageSearchStart: nil,
            projectedUsage: usageInfo,
        )

        if KWWKContextPolicy.enforcesHardLimit(for: contextLimit), metrics.irreducibleTokens > contextLimit {
            Logger.model.errorFile("[KWWK] irreducible turn exceeds context limit (\(metrics.irreducibleTokens) > \(contextLimit))")
            throw KWWKContextPolicy.overflowError
        }

        let threshold = KWWKContextPolicy.compactThreshold(for: contextLimit)
        var activeOutput = initialOutput
        var compacted = false
        if metrics.effectiveTokens >= threshold,
           metrics.hasCompressibleHistory,
           !isPrefixFailed(metrics.prefixDigest)
        {
            let outcome = try await runCompaction(
                rawMessages: rawMessages,
                entryIDs: entryIDs,
                systemPrompt: prompt,
                systemParts: parts,
                followsToolCalls: followsToolCalls,
                tokensBefore: metrics.effectiveTokens,
                prefixDigest: metrics.prefixDigest,
                parentCancellation: nil,
            )
            if case let .compacted(freshOutput) = outcome {
                activeOutput = freshOutput
                compacted = true
            }
        }

        if !compacted,
           KWWKContextPolicy.enforcesHardLimit(for: contextLimit),
           metrics.effectiveTokens > contextLimit
        {
            Logger.model.errorFile("[KWWK] request exceeds context limit (\(metrics.effectiveTokens) > \(contextLimit))")
            throw KWWKContextPolicy.overflowError
        }

        lock.withLock {
            systemPrompt = activeOutput.systemPrompt
            systemParts = activeOutput.systemParts
            lastPostCompactionUsage = compacted ? nil : activeOutput.lastPostCompactionUsage
            initialMessageCount = activeOutput.messages.count
            handledFirstTurn = true
        }
        return activeOutput
    }

    // MARK: Node 2 (Before Each Tool-Loop Request)

    /// `AgentOptions.transformContext` hook. Round 1 reuses Node 1's validated output; subsequent tool-loop rounds
    /// apply any prior compacted base prefix, enforce fast-fail + auto-compact + 100% hard gate with no bypass.
    func transformContext(_ rawMessages: [KWWKAI.Message], cancellation: CancellationHandle?) async -> [KWWKAI.Message] {
        let followsToolCalls = KWWKContextPolicy.followsToolCalls(rawMessages)
        let shouldSkipRoundOne = lock.withLock { () -> Bool in
            guard handledFirstTurn else { return false }
            handledFirstTurn = false
            return rawMessages.count == initialMessageCount
        }
        if shouldSkipRoundOne {
            let sent = await KWWKRequestPasses.replacingGeneratedImages(rawMessages, capabilities: capabilities)
            recordPending(overflow: false, cancelled: false, followsToolCalls: followsToolCalls)
            return sent
        }

        let (base, parts, projectedUsage, initialCount) = lock.withLock {
            (compactedBase, systemParts, lastPostCompactionUsage, initialMessageCount)
        }
        let activeMessages: [KWWKAI.Message]
        let liveUsageSearchStart: Int
        if let base, rawMessages.count >= base.sourceCount {
            activeMessages = base.replacementMessages + Array(rawMessages[base.sourceCount...])
            liveUsageSearchStart = base.replacementMessages.count
        } else {
            activeMessages = rawMessages
            liveUsageSearchStart = initialCount
        }
        let sent = await KWWKRequestPasses.replacingGeneratedImages(activeMessages, capabilities: capabilities)

        let metrics = await measureMetrics(
            rawMessages: activeMessages,
            sentMessages: sent,
            systemParts: parts,
            followsToolCalls: followsToolCalls,
            liveUsageSearchStart: liveUsageSearchStart,
            projectedUsage: base == nil ? projectedUsage : nil,
        )

        if KWWKContextPolicy.enforcesHardLimit(for: contextLimit), metrics.irreducibleTokens > contextLimit {
            Logger.model.errorFile("[KWWK] irreducible tool-loop turn exceeds context limit (\(metrics.irreducibleTokens) > \(contextLimit))")
            recordPending(overflow: true, cancelled: false, followsToolCalls: followsToolCalls)
            return sent
        }

        let threshold = KWWKContextPolicy.compactThreshold(for: contextLimit)
        if metrics.effectiveTokens >= threshold,
           metrics.hasCompressibleHistory,
           !isPrefixFailed(metrics.prefixDigest)
        {
            do {
                let diskSnapshot = await currentProjection()
                let outcome = try await runCompaction(
                    rawMessages: diskSnapshot.output.messages,
                    entryIDs: diskSnapshot.output.entryIDs,
                    systemPrompt: diskSnapshot.output.systemPrompt,
                    systemParts: diskSnapshot.output.systemParts,
                    followsToolCalls: followsToolCalls,
                    tokensBefore: metrics.effectiveTokens,
                    prefixDigest: metrics.prefixDigest,
                    parentCancellation: cancellation,
                )
                if case let .compacted(freshOutput) = outcome {
                    lock.withLock {
                        systemPrompt = freshOutput.systemPrompt
                        systemParts = freshOutput.systemParts
                        lastPostCompactionUsage = nil
                        compactedBase = (sourceCount: rawMessages.count, replacementMessages: freshOutput.messages)
                    }
                    let compactedSent = await KWWKRequestPasses.replacingGeneratedImages(freshOutput.messages, capabilities: capabilities)
                    recordPending(overflow: false, cancelled: false, followsToolCalls: followsToolCalls)
                    return compactedSent
                }
            } catch is InferenceUserCancellationError {
                recordPending(overflow: false, cancelled: true, followsToolCalls: followsToolCalls)
                return sent
            } catch is CancellationError {
                recordPending(overflow: false, cancelled: true, followsToolCalls: followsToolCalls)
                return sent
            } catch {
                Logger.model.errorFile("[KWWK] mid-loop compaction ended with context overflow: \(error.logCode)")
                recordPending(overflow: true, cancelled: false, followsToolCalls: followsToolCalls)
                return sent
            }
        }

        if KWWKContextPolicy.enforcesHardLimit(for: contextLimit),
           metrics.effectiveTokens > contextLimit
        {
            Logger.model.errorFile("[KWWK] tool-loop request exceeds context limit (\(metrics.effectiveTokens) > \(contextLimit))")
            recordPending(overflow: true, cancelled: false, followsToolCalls: followsToolCalls)
            return sent
        }

        recordPending(overflow: false, cancelled: false, followsToolCalls: followsToolCalls)
        return sent
    }

    func takeRequest() -> RequestState {
        lock.withLock {
            defer { pendingRequest = nil }
            return pendingRequest ?? RequestState(overflow: false, cancelled: false, followsToolCalls: lastFollowsToolCalls)
        }
    }

    // MARK: Compaction Execution

    private func runCompaction(
        rawMessages: [KWWKAI.Message],
        entryIDs: [String?],
        systemPrompt: String,
        systemParts: [String],
        followsToolCalls: Bool,
        tokensBefore: Int,
        prefixDigest: Data,
        parentCancellation: CancellationHandle?,
    ) async throws -> CompactionOutcome {
        await setCompactingActivity(true)

        let cancelHandle = CancellationHandle()
        let registration = parentCancellation?.onCancel { _ in cancelHandle.cancel() }
        defer { registration?.cancel() }
        if parentCancellation?.isCancelled == true || Task.isCancelled {
            await setCompactingActivity(false)
            throw InferenceUserCancellationError()
        }

        var nonSystemMessages: [KWWKAI.Message] = []
        var nonSystemEntryIDs: [String?] = []
        for (index, message) in rawMessages.enumerated() where !KWWKContextPolicy.isSystem(message) {
            nonSystemMessages.append(message)
            nonSystemEntryIDs.append(index < entryIDs.count ? entryIDs[index] : nil)
        }

        let accumulator = UsageAccumulator()
        let baseStream = compactionStreamFn
        let meteredStream: StreamFn = { model, context, options in
            let upstream = try await baseStream(model, context, options)
            let (downstream, continuation) = AssistantMessageStream.makeStream()
            Task {
                for await event in upstream {
                    continuation.push(event)
                }
                let final = await upstream.result()
                accumulator.add(final.usage)
                continuation.end(final)
            }
            return downstream
        }

        let compactionContext = AgentContext(systemPrompt: systemPrompt, messages: nonSystemMessages, tools: [])
        let config = KWWKContextPolicy.compactionConfig(for: contextLimit)
        let result = await withTaskCancellationHandler {
            await AgentContextCompactor.compactContext(
                context: compactionContext,
                model: model,
                compactionModel: model,
                sessionId: nil,
                config: config,
                targetTokens: nil,
                additionalMessages: [],
                respectMinimumMessages: false,
                summaryReasoning: summaryReasoning,
                streamFn: meteredStream,
                cancellation: cancelHandle,
            )
        } onCancel: {
            cancelHandle.cancel()
        }

        if Task.isCancelled || cancelHandle.isCancelled || parentCancellation?.isCancelled == true {
            await setCompactingActivity(false)
            throw InferenceUserCancellationError()
        }

        switch result {
        case let .success(compactionResult):
            guard let pureSummary = Self.extractPureSummary(from: compactionResult.messages) else {
                Logger.model.errorFile("[KWWK] compaction returned an empty summary")
                markPrefixFailed(prefixDigest)
                await setCompactingActivity(false)
                if KWWKContextPolicy.enforcesHardLimit(for: contextLimit), tokensBefore > contextLimit {
                    throw KWWKContextPolicy.overflowError
                }
                return .skipped
            }

            let snapshot = await currentProjection()
            let nowMs = ConversationTimestamp.milliseconds(of: Date())
            let recordId = FDConvStore.newId()
            let snapshotFollowsToolCalls = followsToolCalls || KWWKContextPolicy.followsToolCalls(snapshot.output.messages)
            let maxFirstKeptEntryId = Self.irreducibleStartEntryId(
                in: snapshot.output.messages,
                entryIDs: snapshot.output.entryIDs,
                followsToolCalls: snapshotFollowsToolCalls,
            )
            guard let firstKeptEntryId = Self.resolveFirstKeptEntryId(
                firstKeptMessageIndex: compactionResult.firstKeptMessageIndex,
                nonSystemEntryIDs: nonSystemEntryIDs,
                path: snapshot.path,
                maxFirstKeptEntryId: maxFirstKeptEntryId,
            ) else {
                Logger.model.errorFile("[KWWK] compaction could not resolve a valid ancestor firstKeptEntryId; tripping breaker")
                markPrefixFailed(prefixDigest)
                await setCompactingActivity(false)
                if KWWKContextPolicy.enforcesHardLimit(for: contextLimit), tokensBefore > contextLimit {
                    throw KWWKContextPolicy.overflowError
                }
                return .skipped
            }

            guard Self.hasEvictedHistory(
                before: firstKeptEntryId,
                path: snapshot.path,
                rawProjection: snapshot.rawProjection,
            ) else {
                Logger.model.errorFile("[KWWK] compaction evicted zero history entries before \(firstKeptEntryId); tripping breaker")
                markPrefixFailed(prefixDigest)
                await setCompactingActivity(false)
                if KWWKContextPolicy.enforcesHardLimit(for: contextLimit), tokensBefore > contextLimit {
                    throw KWWKContextPolicy.overflowError
                }
                return .skipped
            }

            var snapshotNonSystemMessages: [KWWKAI.Message] = []
            var snapshotNonSystemEntryIDs: [String?] = []
            for (index, message) in snapshot.output.messages.enumerated() where !KWWKContextPolicy.isSystem(message) {
                snapshotNonSystemMessages.append(message)
                snapshotNonSystemEntryIDs.append(index < snapshot.output.entryIDs.count ? snapshot.output.entryIDs[index] : nil)
            }
            guard let firstKeptIndex = snapshotNonSystemEntryIDs.firstIndex(where: { $0 == firstKeptEntryId }) else {
                Logger.model.errorFile("[KWWK] firstKeptEntryId \(firstKeptEntryId) missing from snapshot projection; tripping breaker")
                markPrefixFailed(prefixDigest)
                await setCompactingActivity(false)
                if KWWKContextPolicy.enforcesHardLimit(for: contextLimit), tokensBefore > contextLimit {
                    throw KWWKContextPolicy.overflowError
                }
                return .skipped
            }
            let keptMessages = Array(snapshotNonSystemMessages[firstKeptIndex...])
            let systemSnapshot = Self.buildSystemMessageSnapshot(from: snapshot.rawProjection, timestamp: nowMs)

            let recapMessage = KWWKAI.Message.user(
                KWWKAI.UserMessage(
                    text: Self.wrappedSummary(pureSummary),
                    timestamp: nowMs,
                    source: .compaction,
                ),
            )
            let estimatedAfter = await estimatePostCompactionTokens(
                messages: [recapMessage] + keptMessages,
                systemParts: snapshot.output.systemParts,
            )
            guard estimatedAfter < tokensBefore else {
                Logger.model.errorFile("[KWWK] compaction did not reduce token count (\(estimatedAfter) >= \(tokensBefore)); tripping breaker")
                markPrefixFailed(prefixDigest)
                await setCompactingActivity(false)
                if KWWKContextPolicy.enforcesHardLimit(for: contextLimit), tokensBefore > contextLimit {
                    throw KWWKContextPolicy.overflowError
                }
                return .skipped
            }

            var compaction = ConversationCompaction(
                summary: pureSummary,
                firstKeptEntryId: firstKeptEntryId,
                tokensBefore: Int64(tokensBefore),
                systemMessage: systemSnapshot,
            )
            compaction.tokensAfter = Int64(estimatedAfter)
            compaction.usage = accumulator.piUsage

            let payload: ConversationJSON
            do {
                payload = try ConversationJSONCoding.encode(compaction)
            } catch {
                Logger.model.errorFile("[KWWK] failed to encode compaction payload: \(error.logCode)")
                markPrefixFailed(prefixDigest)
                await setCompactingActivity(false)
                if KWWKContextPolicy.enforcesHardLimit(for: contextLimit), tokensBefore > contextLimit {
                    throw KWWKContextPolicy.overflowError
                }
                return .skipped
            }

            if Task.isCancelled || cancelHandle.isCancelled || parentCancellation?.isCancelled == true {
                await setCompactingActivity(false)
                throw InferenceUserCancellationError()
            }

            let record = FDConvStore.Record(
                id: recordId,
                parentId: nil,
                body: .custom(customType: ConversationFileFormat.CustomType.compaction, data: payload),
            )
            do {
                try await persistCompaction(record)
            } catch {
                if error is InferenceUserCancellationError || error is CancellationError {
                    await setCompactingActivity(false)
                    throw error
                }
                Logger.model.errorFile("[KWWK] failed to persist compaction record: \(error.logCode)")
                markPrefixFailed(prefixDigest)
                await setCompactingActivity(false)
                if KWWKContextPolicy.enforcesHardLimit(for: contextLimit), tokensBefore > contextLimit {
                    throw KWWKContextPolicy.overflowError
                }
                return .skipped
            }

            if Task.isCancelled || cancelHandle.isCancelled || parentCancellation?.isCancelled == true {
                await setCompactingActivity(false)
                throw InferenceUserCancellationError()
            }

            let freshSnapshot = await currentProjection()
            let freshOutput = freshSnapshot.output
            let verifiedAfter = await estimatePostCompactionTokens(
                messages: freshOutput.messages,
                systemParts: freshOutput.systemParts,
            )
            await setCompactingActivity(false)
            Logger.model.infoFile("[KWWK] auto-compacted context from \(tokensBefore) to \(verifiedAfter) tokens")

            if KWWKContextPolicy.enforcesHardLimit(for: contextLimit), verifiedAfter > contextLimit {
                Logger.model.errorFile("[KWWK] post-compaction context still exceeds limit (\(verifiedAfter) > \(contextLimit))")
                throw KWWKContextPolicy.overflowError
            }
            return .compacted(freshOutput)

        case let .failure(failure):
            if case let .failed(reason) = failure,
               reason == AgentContextCompactionError.cancelled.localizedDescription
            {
                await setCompactingActivity(false)
                throw InferenceUserCancellationError()
            }
            Logger.model.errorFile("[KWWK] auto-compaction failed, tripping breaker for current prefix")
            markPrefixFailed(prefixDigest)
            await setCompactingActivity(false)
            if KWWKContextPolicy.enforcesHardLimit(for: contextLimit), tokensBefore > contextLimit {
                throw KWWKContextPolicy.overflowError
            }
            return .skipped
        }
    }

    // MARK: Token Metrics & Irreducible Bounds

    private struct Metrics: Sendable {
        let effectiveTokens: Int
        let localEstimate: Int
        let irreducibleTokens: Int
        let hasCompressibleHistory: Bool
        let prefixDigest: Data
    }

    private func measureMetrics(
        rawMessages: [KWWKAI.Message],
        sentMessages: [KWWKAI.Message],
        systemParts: [String],
        followsToolCalls: Bool,
        liveUsageSearchStart: Int?,
        projectedUsage: (messageIndex: Int, usage: PIUsage)?,
    ) async -> Metrics {
        let capabilities = capabilities
        let placement = placement
        let tools = tools
        let preservesThinking = preservesThinking

        // Resolve provider-reported usage strictly after the latest compaction when available.
        var usageAnchor: (trailingRaw: [KWWKAI.Message], promptTokens: Int, outputTokens: Int)?
        if let searchStart = liveUsageSearchStart, searchStart < rawMessages.count {
            for index in stride(from: rawMessages.count - 1, through: searchStart, by: -1) {
                if case let .assistant(reply) = rawMessages[index] {
                    let prompt = reply.usage.input + reply.usage.cacheRead + reply.usage.cacheWrite
                    if prompt > 0 {
                        usageAnchor = (Array(rawMessages[(index + 1)...]), prompt, reply.usage.output)
                        break
                    }
                }
            }
        }
        if usageAnchor == nil, let projectedUsage, projectedUsage.messageIndex < rawMessages.count {
            let prompt = Int(projectedUsage.usage.input + projectedUsage.usage.cacheRead + projectedUsage.usage.cacheWrite)
            if prompt > 0 {
                usageAnchor = (Array(rawMessages[(projectedUsage.messageIndex + 1)...]), prompt, Int(projectedUsage.usage.output))
            }
        }
        let trailingSent: [KWWKAI.Message]? = if let anchor = usageAnchor {
            await KWWKRequestPasses.replacingGeneratedImages(anchor.trailingRaw, capabilities: capabilities)
        } else {
            nil
        }

        return await Task.detached(priority: .userInitiated) {
            let localEstimate = KWWKContextPolicy.estimateTokens(
                messages: sentMessages,
                systemParts: systemParts,
                tools: tools,
                placement: placement,
                preservesThinking: preservesThinking,
            )
            let effectiveTokens: Int
            if let anchor = usageAnchor, let trailingSent {
                let trailingTokens = KWWKContextPolicy.estimateMessageTokens(
                    trailingSent,
                    placement: placement,
                    preservesThinking: preservesThinking,
                )
                effectiveTokens = anchor.promptTokens + anchor.outputTokens + trailingTokens
            } else {
                effectiveTokens = localEstimate
            }

            let split = Self.irreducibleSplit(in: sentMessages, followsToolCalls: followsToolCalls)
            let irreducibleTokens = KWWKContextPolicy.estimateTokens(
                messages: split.irreducibleMessages,
                systemParts: systemParts,
                tools: tools,
                placement: placement,
                preservesThinking: preservesThinking,
            )
            let prefixDigest = KWWKContextPolicy.digest(split.compressiblePrefix)
            return Metrics(
                effectiveTokens: effectiveTokens,
                localEstimate: localEstimate,
                irreducibleTokens: irreducibleTokens,
                hasCompressibleHistory: split.hasCompressibleHistory,
                prefixDigest: prefixDigest,
            )
        }.value
    }

    private func estimatePostCompactionTokens(messages: [KWWKAI.Message], systemParts: [String]) async -> Int {
        let sent = await KWWKRequestPasses.replacingGeneratedImages(messages, capabilities: capabilities)
        let tools = tools
        let placement = placement
        let preservesThinking = preservesThinking
        return await Task.detached(priority: .userInitiated) {
            KWWKContextPolicy.estimateTokens(
                messages: sent,
                systemParts: systemParts,
                tools: tools,
                placement: placement,
                preservesThinking: preservesThinking,
            )
        }.value
    }

    /// Splits `sentMessages` into the compressible history prefix and the irreducible current tail.
    static func irreducibleSplit(
        in sentMessages: [KWWKAI.Message],
        followsToolCalls: Bool,
    ) -> (irreducibleMessages: [KWWKAI.Message], compressiblePrefix: [KWWKAI.Message], hasCompressibleHistory: Bool) {
        let nonSystem = sentMessages.indices.filter { !KWWKContextPolicy.isSystem(sentMessages[$0]) }
        guard !nonSystem.isEmpty else {
            return ([], [], false)
        }
        let historyStartPos = KWWKContextPolicy.isCompactionSummary(sentMessages[nonSystem[0]]) ? 1 : 0
        let irreducibleStartPos = irreducibleStartPosition(
            in: sentMessages,
            nonSystem: nonSystem,
            historyStartPos: historyStartPos,
            followsToolCalls: followsToolCalls,
        )

        let hasCompressibleHistory = irreducibleStartPos > historyStartPos
        let irreducibleMessages: [KWWKAI.Message] = irreducibleStartPos < nonSystem.count
            ? Array(sentMessages[nonSystem[irreducibleStartPos]...])
            : []
        let compressiblePrefix: [KWWKAI.Message] = hasCompressibleHistory
            ? nonSystem[historyStartPos ..< irreducibleStartPos].map { sentMessages[$0] }
            : []
        return (irreducibleMessages, compressiblePrefix, hasCompressibleHistory)
    }

    /// Returns the `.fdconv` entry ID at the start of the active irreducible turn (`u_current` in Node 1, or the
    /// owning `a_current` of the active tool-call group when `followsToolCalls == true`).
    static func irreducibleStartEntryId(
        in messages: [KWWKAI.Message],
        entryIDs: [String?],
        followsToolCalls: Bool,
    ) -> String? {
        let nonSystem = messages.indices.filter { !KWWKContextPolicy.isSystem(messages[$0]) }
        guard !nonSystem.isEmpty else { return nil }
        let historyStartPos = KWWKContextPolicy.isCompactionSummary(messages[nonSystem[0]]) ? 1 : 0
        let startPos = irreducibleStartPosition(
            in: messages,
            nonSystem: nonSystem,
            historyStartPos: historyStartPos,
            followsToolCalls: followsToolCalls,
        )
        guard startPos < nonSystem.count else { return nil }
        for pos in startPos ..< nonSystem.count {
            let msgIdx = nonSystem[pos]
            if msgIdx < entryIDs.count, let id = entryIDs[msgIdx] {
                return id
            }
        }
        return nil
    }

    private static func irreducibleStartPosition(
        in messages: [KWWKAI.Message],
        nonSystem: [Int],
        historyStartPos: Int,
        followsToolCalls: Bool,
    ) -> Int {
        if !followsToolCalls {
            // Trailing unanswered user messages (excluding any compaction summary).
            var pos = nonSystem.count
            while pos > historyStartPos {
                let message = messages[nonSystem[pos - 1]]
                guard case let .user(user) = message, user.source != .compaction else { break }
                pos -= 1
            }
            return pos
        }
        // Latest tool-call group: owning assistant + its trailing tool results + any trailing visual image carriers.
        var cursor = nonSystem.count - 1
        while cursor >= historyStartPos, !KWWKContextPolicy.isToolResult(messages[nonSystem[cursor]]) {
            if case let .user(user) = messages[nonSystem[cursor]], user.source != .compaction {
                cursor -= 1
            } else {
                break
            }
        }
        var callIDs: Set<String> = []
        while cursor >= historyStartPos, case let .toolResult(result) = messages[nonSystem[cursor]] {
            callIDs.insert(result.toolCallId)
            cursor -= 1
        }
        if !callIDs.isEmpty {
            for candidate in stride(from: cursor, through: historyStartPos, by: -1) {
                guard case let .assistant(reply) = messages[nonSystem[candidate]] else { continue }
                let ownsCall = reply.content.contains { block in
                    if case let .toolCall(call) = block { return callIDs.contains(call.id) }
                    return false
                }
                if ownsCall {
                    return candidate
                }
            }
        }
        if cursor >= historyStartPos, case .assistant = messages[nonSystem[cursor]] {
            return cursor
        }
        return min(cursor + 1, nonSystem.count)
    }

    // MARK: Persistence Helpers

    private static let recapOpenTag = "<previous-session-summary>"
    private static let recapCloseTag = "</previous-session-summary>"

    static func wrappedSummary(_ summary: String) -> String {
        let trimmed = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix(recapOpenTag) { return trimmed }
        return "\(recapOpenTag)\n\(trimmed)\n\(recapCloseTag)"
    }

    static func extractPureSummary(from messages: [KWWKAI.Message]) -> String? {
        guard case let .user(recap)? = messages.first(where: { KWWKContextPolicy.isCompactionSummary($0) }) else {
            return nil
        }
        let raw = recap.content.compactMap { block -> String? in
            if case let .text(text) = block { return text.text }
            return nil
        }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        if raw.hasPrefix(recapOpenTag),
           let open = raw.range(of: recapOpenTag),
           let close = raw.range(of: recapCloseTag, range: open.upperBound ..< raw.endIndex)
        {
            let inner = String(raw[open.upperBound ..< close.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            return inner.isEmpty ? nil : inner
        }
        return raw
    }

    /// Verifies that compacting at `firstKeptEntryId` truly evicts at least one non-compaction, non-system in-context
    /// history message entry on both `path` and the active `rawProjection` (preventing zero-eviction compactions and
    /// infinite re-compaction loops).
    static func hasEvictedHistory(
        before firstKeptEntryId: String,
        path: [ConversationEntry],
        rawProjection: ConversationTree.Projection,
    ) -> Bool {
        guard let pathPos = path.firstIndex(where: { $0.id == firstKeptEntryId }) else {
            return false
        }
        let hasPathEviction = path[..<pathPos].contains { entry in
            ConversationTree.isInContext(entry) && isEvictableHistoryEntry(entry)
        }
        guard hasPathEviction else { return false }

        guard let projPos = rawProjection.entries.firstIndex(where: { $0.entry.id == firstKeptEntryId }) else {
            return false
        }
        return rawProjection.entries[..<projPos].contains { projected in
            guard !projected.entry.isFlowDownCompaction, projected.entry.decodedCompaction == nil else {
                return false
            }
            return projected.messages.contains { message in
                let role = message["role"]?.stringValue
                return role != nil && role != "system" && role != "compactionSummary"
            }
        }
    }

    private static func isEvictableHistoryEntry(_ entry: ConversationEntry) -> Bool {
        if entry.isFlowDownCompaction || entry.decodedCompaction != nil { return false }
        switch entry.body {
        case .message(.user), .message(.assistant), .message(.toolResult), .customMessage, .branchSummary:
            return true
        case let .message(.unknown(raw)):
            let role = raw["role"]?.stringValue
            return role != nil && role != "system" && role != "compactionSummary"
        default:
            return false
        }
    }

    /// Maps `AgentContextCompactionResult.firstKeptMessageIndex` (indexed in non-system planning messages) back to a
    /// real ancestor `.fdconv` entry ID on `path` that is non-`toolResult`, non-holder, non-system/compaction, and NOT
    /// later than `maxFirstKeptEntryId` (start of the active irreducible turn: `u_current` in Node 1, or owning
    /// `a_current` in Node 2). Never falls back to an unpersisted `recordId`.
    static func resolveFirstKeptEntryId(
        firstKeptMessageIndex: Int?,
        nonSystemEntryIDs: [String?],
        path: [ConversationEntry],
        maxFirstKeptEntryId: String?,
    ) -> String? {
        func isToolResultOrHolder(_ entry: ConversationEntry) -> Bool {
            switch entry.body {
            case .message(.toolResult):
                return true
            case let .message(.user(user)):
                return user.fd?.attachmentHolder == true && user.fd?.toolCallGroup != nil
            case let .message(.unknown(raw)):
                if raw["role"]?.stringValue == "toolResult" { return true }
                return raw["role"]?.stringValue == "user"
                    && raw["fd"]?["attachmentHolder"]?.boolValue == true
                    && raw["fd"]?["toolCallGroup"]?.stringValue != nil
            default:
                return false
            }
        }

        func isSystemOrCompaction(_ entry: ConversationEntry) -> Bool {
            if entry.isFlowDownCompaction || entry.decodedCompaction != nil { return true }
            switch entry.body {
            case .compaction, .message(.system):
                return true
            case let .message(.unknown(raw)):
                return raw["role"]?.stringValue == "system"
            default:
                return false
            }
        }

        func isValidKeptEntry(_ entry: ConversationEntry) -> Bool {
            guard ConversationTree.isInContext(entry),
                  !isSystemOrCompaction(entry),
                  !isToolResultOrHolder(entry)
            else { return false }
            return isEvictableHistoryEntry(entry)
        }

        let pathIndexByID = Dictionary(path.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { _, latest in latest })

        var maxPos: Int?
        if let maxFirstKeptEntryId, var bound = pathIndexByID[maxFirstKeptEntryId] {
            if isToolResultOrHolder(path[bound]) {
                var owner: Int?
                for candidate in stride(from: bound - 1, through: 0, by: -1) {
                    let entry = path[candidate]
                    guard ConversationTree.isInContext(entry) else { continue }
                    if case .message(.assistant) = entry.body {
                        owner = candidate
                        break
                    }
                    if case let .message(.unknown(raw)) = entry.body, raw["role"]?.stringValue == "assistant" {
                        owner = candidate
                        break
                    }
                }
                if let owner { bound = owner }
            }
            while bound >= 0, !isValidKeptEntry(path[bound]) {
                bound -= 1
            }
            if bound >= 0 { maxPos = bound }
        }

        var candidatePos: Int?
        if let rawIndex = firstKeptMessageIndex, rawIndex >= 0, rawIndex < nonSystemEntryIDs.count {
            for idx in rawIndex ..< nonSystemEntryIDs.count {
                if let id = nonSystemEntryIDs[idx], let pos = pathIndexByID[id] {
                    candidatePos = pos
                    break
                }
            }
        }
        if candidatePos == nil {
            candidatePos = maxPos
        }
        guard var pos = candidatePos else { return nil }
        if let maxPos, pos > maxPos {
            pos = maxPos
        }

        let upperBound = maxPos ?? (path.count - 1)
        if isToolResultOrHolder(path[pos]) {
            // Walk back to the owning assistant entry on the path (keeping erased assistants that retain tool calls).
            var ownerPos: Int?
            for candidate in stride(from: pos - 1, through: 0, by: -1) {
                let entry = path[candidate]
                guard ConversationTree.isInContext(entry) else { continue }
                if case .message(.assistant) = entry.body {
                    ownerPos = candidate
                    break
                }
                if case let .message(.unknown(raw)) = entry.body, raw["role"]?.stringValue == "assistant" {
                    ownerPos = candidate
                    break
                }
            }
            if let ownerPos {
                pos = ownerPos
            } else {
                while pos <= upperBound, !isValidKeptEntry(path[pos]) {
                    pos += 1
                }
            }
        }

        while pos <= upperBound, !isValidKeptEntry(path[pos]) {
            pos += 1
        }
        if pos > upperBound {
            if let maxPos, isValidKeptEntry(path[maxPos]) {
                pos = maxPos
            } else {
                return nil
            }
        }
        guard pos >= 0, pos < path.count, isValidKeptEntry(path[pos]) else { return nil }
        if let maxPos, pos > maxPos { return nil }
        return path[pos].id
    }

    /// Snapshots the active system prompt text, all active `sections`, and all active `toolsAdded` at compaction time
    /// so subsequent `writeSystemRecordIfChanged` sees zero spurious diffs and `KWWKProjectionBridge` reproduces the
    /// exact system prompt and tool declarations.
    static func buildSystemMessageSnapshot(from projection: ConversationTree.Projection, timestamp: Int64) -> PISystemMessage {
        var prompts: [String] = []
        var sections: [String: String] = [:]
        var declarations: [KWWKAI.Message] = []
        for message in projection.messages where message["role"]?.stringValue == "system" {
            let text = KWWKProjectionBridge.text(of: message)
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                prompts.append(text)
            }
            for (key, value) in message["sections"]?.objectValue ?? [:] {
                if let text = value.stringValue {
                    sections[key] = text
                } else if value.isNull {
                    sections.removeValue(forKey: key)
                }
            }
            let added = (message["toolsAdded"]?.arrayValue ?? []).compactMap(KWWKToolConversion.tool(fromRecord:))
            let removed = (message["toolsRemoved"]?.arrayValue ?? []).compactMap { $0.stringValue ?? $0["name"]?.stringValue }
            if !added.isEmpty || !removed.isEmpty {
                declarations.append(.system(KWWKAI.SystemMessage(toolsAdded: added, toolsRemoved: removed, timestamp: 0)))
            }
        }
        let activeTools = TranscriptTools.currentTools(in: declarations)
        let promptText = prompts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.joined(separator: "\n\n")
        let encodedSections: [String: ConversationJSON]? = sections.isEmpty ? nil : sections.mapValues(ConversationJSON.string)
        let encodedTools: [ConversationJSON]? = activeTools.isEmpty ? nil : activeTools.map(KWWKToolConversion.record(of:))
        return PISystemMessage(
            content: .text(promptText),
            sections: encodedSections,
            toolsAdded: encodedTools,
            toolsRemoved: nil,
            timestamp: timestamp,
        )
    }

    // MARK: Internal Helpers

    private func isPrefixFailed(_ digest: Data) -> Bool {
        lock.withLock { failedPrefixDigests.contains(digest) }
    }

    private func markPrefixFailed(_ digest: Data) {
        lock.withLock { _ = failedPrefixDigests.insert(digest) }
    }

    private func recordPending(overflow: Bool, cancelled: Bool, followsToolCalls: Bool) {
        lock.withLock {
            pendingRequest = RequestState(overflow: overflow, cancelled: cancelled, followsToolCalls: followsToolCalls)
            lastFollowsToolCalls = followsToolCalls
        }
    }

    private final class UsageAccumulator: @unchecked Sendable {
        private let lock = NSLock()
        private var input: Int64 = 0
        private var output: Int64 = 0
        private var cacheRead: Int64 = 0
        private var cacheWrite: Int64 = 0
        private var reasoning: Int64 = 0
        private var totalTokens: Int64 = 0
        private var hasAny = false

        func add(_ usage: KWWKAI.Usage) {
            let total = usage.input + usage.output + usage.cacheRead + usage.cacheWrite + usage.totalTokens + usage.reasoning
            guard total > 0 else { return }
            lock.withLock {
                hasAny = true
                input += Int64(usage.input)
                output += Int64(usage.output)
                cacheRead += Int64(usage.cacheRead)
                cacheWrite += Int64(usage.cacheWrite)
                reasoning += Int64(usage.reasoning)
                totalTokens += Int64(usage.totalTokens)
            }
        }

        var piUsage: PIUsage? {
            lock.withLock {
                guard hasAny else { return nil }
                var result = PIUsage()
                result.input = input
                result.output = output
                result.cacheRead = cacheRead
                result.cacheWrite = cacheWrite
                result.totalTokens = totalTokens
                if reasoning > 0 { result.reasoning = reasoning }
                return result
            }
        }
    }
}
