import ChatClientKit
import CryptoKit
import Foundation
import KWWKAI
import os
import Storage

/// Runs any `kwwk`-backed subscription provider through its native `KWWKAI.APIProvider` implementation, resolving and
/// refreshing credentials on demand via `SubscriptionTokenProviding`, stamping provider-specific headers/metadata/baseURL,
/// retrying once on 401 for refreshing OAuth grants, and normalizing failures to `SubscriptionRequestFailure`.
struct KWWKSubscriptionAPIProvider: APIProvider, APIProviderSessionLifecycle {
    let api: String
    let accountID: String
    let provider: SubscriptionProvider
    let region: SubscriptionRegion?
    let sessionID: String?
    let tokens: (any SubscriptionTokenProviding)?
    let httpClient: any HTTPClient

    var storeID: String {
        KWWKSubscriptionCatalog.storeID(for: provider, region: region) ?? provider.rawValue
    }

    func stream(model: KWWKAI.Model, context: KWWKAI.Context, options: StreamOptions?) -> AssistantMessageStream {
        let (stream, continuation) = AssistantMessageStream.makeStream()
        Task.detached { [self] in
            await run(model: model, context: context, options: options, out: continuation)
        }
        return stream
    }

    func closeSession(sessionId: String) async {
        if provider == .cursor {
            await CursorAgentProvider(httpClient: httpClient).closeSession(sessionId: sessionId)
        }
    }

    // MARK: Execution

    private func run(
        model: KWWKAI.Model,
        context: KWWKAI.Context,
        options: StreamOptions?,
        out: AssistantMessageStream.Continuation,
    ) async {
        guard let tokens else {
            let failure = SubscriptionRequestFailure.failure(.signInRequired(provider))
            return finishWithFailure(failure, model: model, out: out)
        }

        let initialCreds: OAuthCredentials
        do {
            try options?.cancellation?.throwIfCancelled()
            initialCreds = try await tokens.kwwkCredentials(for: accountID, provider: provider)
        } catch is CancellationError {
            return finishAborted(model: model, out: out)
        } catch let error as SubscriptionError {
            return finishWithFailure(SubscriptionRequestFailure.failure(error), model: model, out: out)
        } catch {
            let failure = ProviderFailure(message: error.localizedDescription, shouldRetry: false)
            return finishWithFailure(failure, model: model, out: out)
        }

        let firstResult = await forwardAttempt(
            credentials: initialCreds,
            model: model,
            context: context,
            options: options,
            out: out,
            bufferBeforeFirstContent: true,
        )

        switch firstResult {
        case .completed:
            return
        case let .authRejected(originalMessage):
            do {
                let replacement = try await tokens.kwwkCredentials(for: accountID, replacing: initialCreds.access, provider: provider)
                if provider.isRefreshingOAuth {
                    _ = await forwardAttempt(
                        credentials: replacement,
                        model: model,
                        context: context,
                        options: options,
                        out: out,
                        bufferBeforeFirstContent: false,
                    )
                    return
                }
                let expired = SubscriptionRequestFailure.failure(.signInExpired(provider), status: 401)
                finishWithFailure(expired, model: model, out: out)
            } catch let error as SubscriptionError {
                finishWithFailure(SubscriptionRequestFailure.failure(error, status: 401), model: model, out: out)
            } catch is CancellationError {
                finishAborted(model: model, out: out)
            } catch {
                let mapped = mappedFailure(from: originalMessage.failure, fallbackMessage: error.localizedDescription)
                finishWithFailure(mapped, model: model, out: out)
            }
        }
    }

    private enum AttemptOutcome {
        case completed
        case authRejected(KWWKAI.AssistantMessage)
    }

    private func forwardAttempt(
        credentials: OAuthCredentials,
        model: KWWKAI.Model,
        context: KWWKAI.Context,
        options: StreamOptions?,
        out: AssistantMessageStream.Continuation,
        bufferBeforeFirstContent: Bool,
    ) async -> AttemptOutcome {
        var (delegate, routedModel, stampedOptions) = makeDelegate(
            credentials: credentials,
            model: model,
            options: options,
        )
        var normalizedContext = context
        if normalizedContext.tools?.isEmpty == true {
            normalizedContext.tools = nil
        }
        if normalizedContext.tools == nil {
            stampedOptions.toolChoice = nil
            stampedOptions.parallelToolCalls = nil
        }
        let upstream = delegate.stream(model: routedModel, context: normalizedContext, options: stampedOptions)
        var pendingEvents: [AssistantMessageEvent] = []
        var flushed = !bufferBeforeFirstContent

        for await event in upstream {
            switch event {
            case .error(let reason, var message):
                if !flushed, reason == .error, isAuthenticationFailure(message) {
                    return .authRejected(message)
                }
                if !flushed {
                    pendingEvents.forEach(out.push)
                    flushed = true
                }
                if reason == .error {
                    let mapped = mappedFailure(from: message.failure, fallbackMessage: message.errorMessage)
                    message.failure = mapped
                    message.errorMessage = mapped.message
                    out.push(.error(reason: reason, error: message))
                    out.end(message)
                } else {
                    out.push(.error(reason: reason, error: message))
                    out.end(message)
                }
                return .completed
            case let .done(reason, message):
                if !flushed {
                    pendingEvents.forEach(out.push)
                    flushed = true
                }
                out.push(.done(reason: reason, message: message))
                out.end(message)
                return .completed
            case .start:
                if flushed {
                    out.push(event)
                } else {
                    pendingEvents.append(event)
                }
            default:
                if !flushed {
                    pendingEvents.forEach(out.push)
                    pendingEvents.removeAll(keepingCapacity: false)
                    flushed = true
                }
                out.push(event)
            }
        }

        var final = await upstream.result()
        if !flushed, final.stopReason == .error, isAuthenticationFailure(final) {
            return .authRejected(final)
        }
        if !flushed {
            pendingEvents.forEach(out.push)
        }
        if final.stopReason == .error {
            let mapped = mappedFailure(from: final.failure, fallbackMessage: final.errorMessage)
            final.failure = mapped
            final.errorMessage = mapped.message
            out.push(.error(reason: .error, error: final))
        }
        out.end(final)
        return .completed
    }

    // MARK: Native Provider Dispatch

    private func makeDelegate(
        credentials: OAuthCredentials,
        model: KWWKAI.Model,
        options: StreamOptions?,
    ) -> (any APIProvider, KWWKAI.Model, StreamOptions) {
        var routedModel = model
        var stamped = options ?? StreamOptions()
        if stamped.sessionId == nil, let sessionID, !sessionID.isEmpty {
            stamped.sessionId = sessionID
        }

        switch provider {
        case .chatGPT:
            let delegate = ProviderVariants.chatgptCodex(
                client: ChatGPTHTTPClient(inner: httpClient),
                webSocketClient: nil,
                originator: ChatGPTHTTPClient.originator,
            )
            let headers = KWWKSubscriptionCatalog.chatGPTAccountID(from: credentials).map { ["chatgpt-account-id": $0] }
            stamped.resolvedAuth = ResolvedProviderAuth(token: credentials.access, scheme: .bearer, headers: headers ?? [:])
            return (delegate, routedModel, stamped)

        case .claude:
            let delegate = ProviderVariants.anthropicOAuth(accessToken: nil, client: httpClient)
            stamped.resolvedAuth = ResolvedProviderAuth(token: credentials.access, scheme: .bearer)
            return (delegate, routedModel, stamped)

        case .githubCopilot:
            let baseURLString = KWWKSubscriptionCatalog.copilotBaseURL(from: credentials)
            let baseURL = URL(string: baseURLString) ?? URL(string: "https://api.individual.githubcopilot.com")!
            routedModel.baseURL = baseURLString
            let candidates = ProviderVariants.githubCopilotProviders(
                client: httpClient,
                integrationID: "vscode-chat",
                baseURL: baseURL,
            )
            let delegate = candidates.first { $0.api == model.api } ?? candidates[0]
            stamped.resolvedAuth = ResolvedProviderAuth(token: credentials.access, scheme: .bearer, baseURL: baseURLString)
            return (delegate, routedModel, stamped)

        case .cursor:
            let delegate = CursorAgentProvider(httpClient: httpClient)
            stamped.resolvedAuth = ResolvedProviderAuth(token: credentials.access, scheme: .bearer)
            return (delegate, routedModel, stamped)

        case .devin:
            let delegate = DevinAgentProvider(client: httpClient)
            let baseURL: String? = if case let .string(endpoint)? = credentials.extras["apiEndpoint"], !endpoint.isEmpty {
                endpoint
            } else {
                nil
            }
            stamped.resolvedAuth = ResolvedProviderAuth(token: credentials.access, scheme: .bearer, baseURL: baseURL)
            return (delegate, routedModel, stamped)

        case .kiro:
            let delegate = KiroProvider(client: httpClient)
            let apiRegion = KiroOAuth.apiRegion(credentials) ?? "us-east-1"
            let runtimeBase = KiroModels.runtimeURL(region: apiRegion)
            routedModel.baseURL = runtimeBase
            var metadata: [String: JSONValue] = [:]
            if let profile = KiroOAuth.profileArn(credentials) {
                metadata["profileArn"] = .string(profile)
            }
            stamped.resolvedAuth = ResolvedProviderAuth(
                token: credentials.access,
                scheme: .bearer,
                baseURL: runtimeBase,
                metadata: metadata,
            )
            return (delegate, routedModel, stamped)

        case .qoder:
            let delegate = QoderChatProvider(client: httpClient)
            let metadata = credentials.extras.filter { ["uid", "machineId", "name", "email"].contains($0.key) }
            stamped.resolvedAuth = ResolvedProviderAuth(token: credentials.access, scheme: .bearer, metadata: metadata)
            return (delegate, routedModel, stamped)

        case .workBuddy:
            let site = WorkBuddySite.site(id: storeID) ?? .international
            let delegate = WorkBuddyProvider(site: site, client: httpClient)
            stamped.resolvedAuth = ResolvedProviderAuth(
                token: credentials.access,
                scheme: .bearer,
                headers: WorkBuddyOAuth.accountHeaders(credentials, site: site),
            )
            return (delegate, routedModel, stamped)

        case .trae:
            let site = TraeSite.site(id: storeID) ?? .international
            let delegate = TraeProvider(site: site, client: httpClient)
            stamped.resolvedAuth = ResolvedProviderAuth(
                headers: Self.traeAccountHeaders(token: credentials.access, credentials: credentials),
            )
            return (delegate, routedModel, stamped)

        case .raccoon:
            let delegate = RaccoonProvider(client: httpClient)
            let orgCode: String = if case let .string(value)? = credentials.extras[RaccoonOAuth.officeIdentityExtra] {
                value
            } else {
                ""
            }
            stamped.resolvedAuth = ResolvedProviderAuth(
                token: credentials.access,
                scheme: .bearer,
                headers: ["X-Org-Code": orgCode],
            )
            return (delegate, routedModel, stamped)

        case .kimiCode:
            let delegate = AnthropicProvider(
                client: httpClient,
                authHeaderBuilder: { key in ["Authorization": "Bearer \(key.trimmingCharacters(in: .whitespacesAndNewlines))"] },
            )
            stamped.resolvedAuth = ResolvedProviderAuth(token: credentials.access, scheme: .bearer)
            return (delegate, routedModel, stamped)

        case .xai:
            let delegate = OpenAICompletionsProvider(client: httpClient)
            stamped.resolvedAuth = ResolvedProviderAuth(token: credentials.access, scheme: .bearer)
            return (delegate, routedModel, stamped)

        case .googleAIUltra:
            let delegate = GoogleInteractionsProvider(client: httpClient)
            stamped.resolvedAuth = ResolvedProviderAuth(token: credentials.access, scheme: .bearer)
            return (delegate, routedModel, stamped)

        case .zai:
            let delegate = OpenAICompletionsProvider(client: httpClient)
            stamped.resolvedAuth = ResolvedProviderAuth(token: credentials.access, scheme: .bearer)
            return (delegate, routedModel, stamped)

        case .openCodeZen:
            let candidates = ProviderVariants.openCodeProviders(plan: .zen, apiKey: nil, client: httpClient)
            let delegate = candidates.first { $0.api == model.api } ?? candidates[0]
            stamped.resolvedAuth = ResolvedProviderAuth(token: credentials.access, scheme: .bearer)
            return (delegate, routedModel, stamped)

        case .fireworksNexus:
            let candidates = ProviderVariants.fireworksNexusProviders(apiKey: nil, client: httpClient)
            let delegate = candidates.first { $0.api == model.api } ?? candidates[0]
            stamped.resolvedAuth = ResolvedProviderAuth(token: credentials.access, scheme: .bearer)
            return (delegate, routedModel, stamped)

        case .openRouter, .openCodeGo:
            let delegate = OpenAICompletionsProvider(client: httpClient)
            stamped.resolvedAuth = ResolvedProviderAuth(token: credentials.access, scheme: .bearer)
            return (delegate, routedModel, stamped)
        }
    }

    // MARK: Error Mapping & Helpers

    private func isAuthenticationFailure(_ message: KWWKAI.AssistantMessage) -> Bool {
        if message.failure?.category == .contextOverflow
            || SubscriptionContextOverflow.isRemoteContextOverflow(failure: message.failure, message: message.errorMessage)
        {
            return false
        }
        if message.failure?.httpStatus == 401 { return true }
        let code = message.failure?.providerCode?.lowercased() ?? ""
        if code == "authentication_error" || code == "unauthorized" || code == "invalid_api_key" {
            return true
        }
        return false
    }

    private func mappedFailure(from failure: ProviderFailure?, fallbackMessage: String?) -> ProviderFailure {
        let status = failure?.httpStatus
        let message = (failure?.message.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty)
            ?? (fallbackMessage?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty)
        if provider == .kimiCode,
           status == 413 || (status == 400 && (
               message?.contains("2097152") == true
                   || failure?.providerCode?.contains("2097152") == true
           ))
        {
            return SubscriptionRequestFailure.failure(
                .payloadTooLarge(.kimiCode),
                status: status,
                code: nil,
                requestID: failure?.requestId,
            )
        }
        if failure?.category == .contextOverflow || SubscriptionContextOverflow.isRemoteContextOverflow(failure: failure, message: message) {
            let candidateCode = failure?.providerCode?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            let candidate = ProviderFailure(
                message: message ?? SubscriptionContextOverflow.overflowErrorMessage,
                httpStatus: status,
                providerCode: candidateCode ?? SubscriptionContextOverflow.overflowProviderCode,
                requestId: failure?.requestId,
                shouldRetry: false,
                upstreamMessage: failure?.upstreamMessage,
            )
            if candidate.category == .contextOverflow { return candidate }
            return ProviderFailure(
                message: message ?? SubscriptionContextOverflow.overflowErrorMessage,
                httpStatus: 400,
                providerCode: SubscriptionContextOverflow.overflowProviderCode,
                requestId: failure?.requestId,
                shouldRetry: false,
                upstreamMessage: failure?.upstreamMessage,
            )
        }
        let details = SubscriptionRequestFailure.Details(
            code: failure?.providerCode,
            httpCode: status,
            type: nil,
            limitSource: nil,
            message: message,
            param: nil,
            isErrorObject: message != nil,
        )
        let subError = provider == .chatGPT
            ? SubscriptionRequestFailure.codexError(status: status, details: details)
            : SubscriptionRequestFailure.error(status: status, details: details, provider: provider)
        return SubscriptionRequestFailure.failure(
            subError,
            status: status,
            code: failure?.providerCode,
            requestID: failure?.requestId,
        )
    }

    private func finishWithFailure(_ failure: ProviderFailure, model: KWWKAI.Model, out: AssistantMessageStream.Continuation) {
        let failed = KWWKAI.AssistantMessage(
            content: [],
            api: model.api,
            provider: model.provider,
            model: model.id,
            stopReason: .error,
            errorMessage: failure.message,
            failure: failure,
        )
        out.push(.error(reason: .error, error: failed))
        out.end(failed)
    }

    private func finishAborted(model: KWWKAI.Model, out: AssistantMessageStream.Continuation) {
        let aborted = KWWKAI.AssistantMessage(
            content: [],
            api: model.api,
            provider: model.provider,
            model: model.id,
            stopReason: .aborted,
            errorMessage: InferenceUserCancellationError().errorDescription,
        )
        out.push(.error(reason: .aborted, error: aborted))
        out.end(aborted)
    }

    /// Mirrors `TraeWire.accountHeaders` using public `TraeOAuth` extra keys.
    private static func traeAccountHeaders(token: String, credentials: OAuthCredentials) -> [String: String] {
        func extra(_ key: String) -> String? {
            guard case let .string(raw)? = credentials.extras[key] else { return nil }
            return raw.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        }
        let userID = extra(TraeOAuth.userIDExtra) ?? ""
        let machineID = extra(TraeOAuth.machineIDExtra) ?? {
            let seed = userID.isEmpty ? token : userID
            return SHA256.hash(data: Data(seed.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
        }()
        let deviceID = extra(TraeOAuth.deviceIDExtra) ?? machineID
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let trace = bytes.map { String(format: "%02x", $0) }.joined()
        return [
            "Authorization": "Cloud-IDE-JWT \(token)",
            "X-Ide-Token": token,
            "X-Cloudide-Token": token,
            "x-uid": userID,
            "x-machine-id": machineID,
            "x-device-id": deviceID,
            "x-custom-trace-id": trace,
            "x-flow-traceparent": "04-\(trace)-\(trace.prefix(16))-01",
        ]
    }
}

/// Bridges `ChatService` auxiliary inference (title generation, chat template generation, rewriting, Shortcuts, translation,
/// and model verification) onto any `KWWKAI.APIProvider`, so non-OpenAI `kwwk` subscription protocols work everywhere in
/// FlowDown.
final class KWWKChatServiceAdapter: ChatService, @unchecked Sendable {
    typealias ToolCallEventHandler = @Sendable ([ToolCallStreamEvent]) async -> Void

    let errorCollector = ErrorCollector.new()
    private let model: KWWKAI.Model
    private let provider: any APIProvider
    private let sessionID: String?
    private let targetToolName: String?
    private let onToolCallEvents: ToolCallEventHandler?

    init(
        model: KWWKAI.Model,
        provider: any APIProvider,
        sessionID: String? = nil,
        targetToolName: String? = nil,
        onToolCallEvents: ToolCallEventHandler? = nil,
    ) {
        self.model = model
        self.provider = provider
        self.sessionID = sessionID ?? (provider as? KWWKSubscriptionAPIProvider)?.sessionID
        self.targetToolName = targetToolName?.lowercased()
        self.onToolCallEvents = onToolCallEvents
    }

    func streamingChat(body: ChatRequestBody) async throws -> AnyAsyncSequence<ChatResponseChunk> {
        let context = Self.makeContext(from: body, model: model)
        let cancellation = CancellationHandle()
        var options = StreamOptions()
        options.cancellation = cancellation
        if let sessionID, !sessionID.isEmpty {
            options.sessionId = sessionID
        }
        if let maxTokens = body.maxCompletionTokens, maxTokens > 0 {
            options.maxTokens = maxTokens
        }
        if context.tools?.isEmpty == false, let choice = body.toolChoice {
            options.toolChoice = Self.mapToolChoice(choice)
        }
        let upstream = provider.stream(model: model, context: context, options: options)
        let collector = errorCollector
        let lifecycle = provider as? any APIProviderSessionLifecycle
        let activeSessionID = options.sessionId
        let closeGate = OSAllocatedUnfairLock(initialState: false)
        let closeSessionOnce: @Sendable () async -> Void = {
            guard let lifecycle, let activeSessionID, !activeSessionID.isEmpty else { return }
            let shouldClose = closeGate.withLock { closed -> Bool in
                guard !closed else { return false }
                closed = true
                return true
            }
            guard shouldClose else { return }
            await lifecycle.closeSession(sessionId: activeSessionID)
        }
        let targetToolName = targetToolName
        let onToolCallEvents = onToolCallEvents

        let stream = AsyncThrowingStream<ChatResponseChunk, Error> { continuation in
            let task = Task {
                var toolStates: [Int: ToolStreamSlot] = [:]
                var completedNormallyOrErrored = false
                defer {
                    if !completedNormallyOrErrored {
                        Task { await closeSessionOnce() }
                    }
                }
                for await event in upstream {
                    if Task.isCancelled { break }
                    switch event {
                    case let .textDelta(_, delta, _):
                        if !delta.isEmpty { continuation.yield(.text(delta)) }
                    case let .thinkingDelta(_, delta, _):
                        if !delta.isEmpty { continuation.yield(.reasoning(delta)) }
                    case let .toolCallStart(contentIndex, partial):
                        if let onToolCallEvents {
                            let events = Self.recordToolStart(contentIndex: contentIndex, partial: partial, targetToolName: targetToolName, slots: &toolStates)
                            if !events.isEmpty { await onToolCallEvents(events) }
                        }
                    case let .toolCallDelta(contentIndex, delta, partial):
                        if let onToolCallEvents {
                            let events = Self.recordToolDelta(contentIndex: contentIndex, delta: delta, partial: partial, targetToolName: targetToolName, slots: &toolStates)
                            if !events.isEmpty { await onToolCallEvents(events) }
                        }
                    case let .toolCallEnd(contentIndex, call, _):
                        let args = call.unparsedArguments?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? Self.encodeJSON(call.arguments)
                        if let onToolCallEvents {
                            let events = Self.recordToolEnd(contentIndex: contentIndex, call: call, args: args, targetToolName: targetToolName, slots: &toolStates)
                            if !events.isEmpty { await onToolCallEvents(events) }
                        }
                        continuation.yield(.tool(ToolRequest(id: call.id, name: call.name, args: args)))
                    case let .image(_, image, _):
                        if let raw = Data(base64Encoded: image.data), !raw.isEmpty {
                            continuation.yield(.image(ChatClientKit.ImageContent(data: raw, mimeType: image.mimeType)))
                        }
                    case let .error(reason, message):
                        if reason == .aborted {
                            completedNormallyOrErrored = true
                            await closeSessionOnce()
                            continuation.finish(throwing: CancellationError())
                            return
                        }
                        let text = message.errorMessage?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                            ?? message.failure?.message
                            ?? String(localized: "Request failed.")
                        await collector.collect(text)
                        completedNormallyOrErrored = true
                        await closeSessionOnce()
                        continuation.finish(throwing: NSError.localized(text))
                        return
                    case .done:
                        completedNormallyOrErrored = true
                        await closeSessionOnce()
                        continuation.finish()
                        return
                    default:
                        break
                    }
                }
                completedNormallyOrErrored = true
                await closeSessionOnce()
                continuation.finish()
            }
            continuation.onTermination = { _ in
                cancellation.cancel()
                task.cancel()
                Task { await closeSessionOnce() }
            }
        }
        return AnyAsyncSequence(stream)
    }

    static func mapToolChoice(_ choice: ChatRequestBody.ToolChoice) -> KWWKAI.ToolChoice {
        switch choice {
        case .auto: .auto
        case .required: .required
        case let .function(name): .tool(name: name)
        }
    }

    private struct ToolStreamSlot {
        let key: String
        var callID: String?
        var name: String = ""
        var pending: [String] = []
        var matched = false
    }

    private static func partialToolCall(at contentIndex: Int, in partial: KWWKAI.AssistantMessage) -> KWWKAI.ToolCall? {
        guard partial.content.indices.contains(contentIndex),
              case let .toolCall(call) = partial.content[contentIndex]
        else { return nil }
        return call
    }

    private static func matchesTarget(_ name: String, target: String?) -> Bool {
        guard !name.isEmpty else { return false }
        guard let target else { return true }
        let lower = name.lowercased()
        return lower == target || lower.hasSuffix(".\(target)")
    }

    private static func recordToolStart(
        contentIndex: Int,
        partial: KWWKAI.AssistantMessage,
        targetToolName: String?,
        slots: inout [Int: ToolStreamSlot],
    ) -> [ToolCallStreamEvent] {
        var slot = slots[contentIndex] ?? ToolStreamSlot(key: "kwwk-tool-\(contentIndex)")
        if let call = partialToolCall(at: contentIndex, in: partial) {
            if !call.id.isEmpty { slot.callID = call.id }
            if !call.name.isEmpty { slot.name = call.name }
        }
        if !slot.matched, matchesTarget(slot.name, target: targetToolName) {
            slot.matched = true
        }
        var events: [ToolCallStreamEvent] = []
        if slot.matched, !slot.pending.isEmpty {
            events.append(.init(key: slot.key, callID: slot.callID, payload: .delta(slot.pending.joined())))
            slot.pending.removeAll()
        }
        slots[contentIndex] = slot
        return events
    }

    private static func recordToolDelta(
        contentIndex: Int,
        delta: String,
        partial: KWWKAI.AssistantMessage,
        targetToolName: String?,
        slots: inout [Int: ToolStreamSlot],
    ) -> [ToolCallStreamEvent] {
        var slot = slots[contentIndex] ?? ToolStreamSlot(key: "kwwk-tool-\(contentIndex)")
        if let call = partialToolCall(at: contentIndex, in: partial) {
            if !call.id.isEmpty, (slot.callID ?? "").isEmpty { slot.callID = call.id }
            if !call.name.isEmpty, slot.name.isEmpty { slot.name = call.name }
        }
        if !slot.matched, matchesTarget(slot.name, target: targetToolName) {
            slot.matched = true
        }
        if !delta.isEmpty, slot.matched || slot.name.isEmpty {
            slot.pending.append(delta)
        }
        var events: [ToolCallStreamEvent] = []
        if slot.matched, !slot.pending.isEmpty {
            events.append(.init(key: slot.key, callID: slot.callID, payload: .delta(slot.pending.joined())))
            slot.pending.removeAll()
        }
        slots[contentIndex] = slot
        return events
    }

    private static func recordToolEnd(
        contentIndex: Int,
        call: KWWKAI.ToolCall,
        args: String,
        targetToolName: String?,
        slots: inout [Int: ToolStreamSlot],
    ) -> [ToolCallStreamEvent] {
        var slot = slots[contentIndex] ?? ToolStreamSlot(key: "kwwk-tool-\(contentIndex)")
        if !call.id.isEmpty { slot.callID = call.id }
        if !call.name.isEmpty { slot.name = call.name }
        if !slot.matched, matchesTarget(slot.name, target: targetToolName) {
            slot.matched = true
        }
        var events: [ToolCallStreamEvent] = []
        if slot.matched {
            if !slot.pending.isEmpty {
                events.append(.init(key: slot.key, callID: slot.callID, payload: .delta(slot.pending.joined())))
                slot.pending.removeAll()
            }
            if !args.isEmpty {
                events.append(.init(key: slot.key, callID: slot.callID, payload: .completed(args)))
            }
        }
        slots[contentIndex] = slot
        return events
    }

    private static func makeContext(from body: ChatRequestBody, model: KWWKAI.Model) -> KWWKAI.Context {
        var systemParts: [String] = []
        var messages: [KWWKAI.Message] = []
        let now = Timestamp.now()

        for message in body.messages {
            switch message {
            case let .system(content, _), let .developer(content, _):
                let text = plainText(content)
                if !text.isEmpty { systemParts.append(text) }
            case let .user(content, _):
                switch content {
                case let .text(text):
                    messages.append(.user(KWWKAI.UserMessage(content: [.text(KWWKAI.TextContent(text: text))], timestamp: now)))
                case let .parts(parts):
                    var blocks: [KWWKAI.UserBlock] = []
                    for part in parts {
                        switch part {
                        case let .text(text):
                            blocks.append(.text(KWWKAI.TextContent(text: text)))
                        case let .imageURL(url, _):
                            if let image = decodeDataURLImage(url) {
                                blocks.append(.image(image))
                            }
                        case .audioBase64:
                            break
                        }
                    }
                    if !blocks.isEmpty {
                        messages.append(.user(KWWKAI.UserMessage(content: blocks, timestamp: now)))
                    }
                }
            case let .assistant(content, toolCalls, reasoning):
                var blocks: [KWWKAI.AssistantBlock] = []
                if let reasoning, !reasoning.isEmpty {
                    blocks.append(.thinking(KWWKAI.ThinkingContent(thinking: reasoning)))
                }
                if let content {
                    let text = plainText(content)
                    if !text.isEmpty { blocks.append(.text(KWWKAI.TextContent(text: text))) }
                }
                for call in toolCalls ?? [] {
                    let args = decodeJSON(call.function.arguments ?? "{}")
                    blocks.append(.toolCall(KWWKAI.ToolCall(id: call.id, name: call.function.name, arguments: args)))
                }
                messages.append(.assistant(KWWKAI.AssistantMessage(
                    content: blocks,
                    api: model.api,
                    provider: model.provider,
                    model: model.id,
                    stopReason: (toolCalls?.isEmpty == false) ? .toolUse : .stop,
                    timestamp: now,
                )))
            case let .tool(content, toolCallID):
                messages.append(.toolResult(KWWKAI.ToolResultMessage(
                    toolCallId: toolCallID,
                    toolName: "tool",
                    content: [.text(KWWKAI.TextContent(text: plainText(content)))],
                    timestamp: now,
                )))
            }
        }

        let tools: [KWWKAI.Tool]? = body.tools?.compactMap { tool in
            guard case let .function(name, description, parameters, _) = tool else { return nil }
            let schema: JSONValue = if let parameters,
                                       let data = try? JSONEncoder().encode(parameters),
                                       let decoded = try? JSONDecoder().decode(JSONValue.self, from: data)
            {
                decoded
            } else {
                .object(["type": .string("object"), "properties": .object([:])])
            }
            return KWWKAI.Tool(name: name, description: description ?? "", parameters: schema)
        }

        let systemPrompt = systemParts.joined(separator: "\n\n")
        return KWWKAI.Context(
            systemPrompt: systemPrompt.isEmpty ? nil : systemPrompt,
            messages: messages,
            tools: tools?.isEmpty == true ? nil : tools,
        )
    }

    private static func plainText(_ content: ChatRequestBody.Message.MessageContent<String, [String]>) -> String {
        switch content {
        case let .text(value): value
        case let .parts(parts): parts.joined(separator: "\n")
        }
    }

    private static func decodeDataURLImage(_ url: URL) -> KWWKAI.ImageContent? {
        let raw = url.absoluteString
        guard raw.hasPrefix("data:"), let comma = raw.range(of: ";base64,") else { return nil }
        let mime = String(raw[raw.index(raw.startIndex, offsetBy: 5) ..< comma.lowerBound])
        let base64 = String(raw[comma.upperBound...])
        return KWWKAI.ImageContent(data: base64, mimeType: mime.isEmpty ? "image/png" : mime)
    }

    private static func decodeJSON(_ text: String) -> JSONValue {
        guard let data = text.data(using: .utf8),
              let value = try? JSONDecoder().decode(JSONValue.self, from: data),
              case .object = value
        else { return .object([:]) }
        return value
    }

    private static func encodeJSON(_ value: JSONValue) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }
}
