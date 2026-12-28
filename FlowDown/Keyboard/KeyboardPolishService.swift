import CryptoKit
import Foundation
import Security

enum KeyboardPolishFailureReason: Equatable, Sendable {
    case offline
    case timedOut
    case authExpired
    case quotaOrRateLimited
    case serverError
    case emptyOutput
}

enum KeyboardPolishOutcome: Equatable, Sendable {
    case polished(String)
    case fallbackToRaw(text: String, reason: KeyboardPolishFailureReason)
}

protocol KeyboardPolishServing: Sendable {
    func polish(
        rawTranscript: String,
        wavAudioData: Data?,
        audioDurationSeconds: TimeInterval,
        account: KeyboardSubscriptionAccount,
    ) async -> KeyboardPolishOutcome
}

/// Ultra-lightweight pure-`URLSession` polisher and multimodal audio transcriber for the 14 keyboard
/// subscription providers. Enforces a strict 9-second budget and always preserves raw speech text on failure.
final class KeyboardPolishService: KeyboardPolishServing, @unchecked Sendable {
    typealias HTTPExecutor = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    static let requestTimeoutSeconds: TimeInterval = 9.0
    static let minimumRemainingBudgetSeconds: TimeInterval = 0.1

    static var appUserAgent: String { appUserAgent(bundle: .main) }

    static func appUserAgent(bundle: Bundle) -> String {
        let raw = (bundle.infoDictionary?["CFBundleShortVersionString"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let version = (raw?.isEmpty == false) ? raw! : "6.0.6"
        return "FlowDown/\(version)"
    }

    static let textPolishSystemPrompt =
        "Clean up dictated speech into ready-to-send text. Fix punctuation, remove filler words and verbal stumbles, preserve the speaker's original language, tone, and meaning, fix technical or mixed CJK/English spacing, and output ONLY the final text with no commentary, quotes, or explanations."

    static let audioTranscribeSystemPrompt =
        "Transcribe the spoken audio accurately into ready-to-send text. Fix punctuation, remove filler words and verbal stumbles, preserve the speaker's original language and mixed CJK/English terms, and output ONLY the final text with no commentary, quotes, or explanations."

    let credentialManager: KeyboardCredentialManager
    let httpExecutor: HTTPExecutor
    let timeoutSeconds: TimeInterval

    init(
        credentialManager: KeyboardCredentialManager = KeyboardCredentialManager(),
        timeoutSeconds: TimeInterval = requestTimeoutSeconds,
        httpExecutor: HTTPExecutor? = nil,
    ) {
        self.credentialManager = credentialManager
        self.timeoutSeconds = timeoutSeconds
        if let httpExecutor {
            self.httpExecutor = httpExecutor
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = timeoutSeconds
            config.timeoutIntervalForResource = timeoutSeconds
            config.httpCookieAcceptPolicy = .never
            config.httpShouldSetCookies = false
            config.urlCache = nil
            let session = URLSession(configuration: config)
            self.httpExecutor = { request in
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else {
                    throw URLError(.badServerResponse)
                }
                return (data, http)
            }
        }
    }

    func polish(
        rawTranscript: String,
        wavAudioData: Data?,
        audioDurationSeconds: TimeInterval,
        account: KeyboardSubscriptionAccount,
    ) async -> KeyboardPolishOutcome {
        let trimmedRaw = rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasAudio = (wavAudioData?.count ?? 0) > KeyboardWAVRecorder.headerByteCount
        guard !trimmedRaw.isEmpty || hasAudio else {
            return .fallbackToRaw(text: "", reason: .emptyOutput)
        }

        // Single unified deadline covering initial auth/lock/refresh, first request, 401 refresh/lock, and retry.
        let deadline = Date().addingTimeInterval(max(0, timeoutSeconds))
        let minStepBudget: TimeInterval = timeoutSeconds > Self.minimumRemainingBudgetSeconds
            ? Self.minimumRemainingBudgetSeconds
            : 0.0

        func hasRemainingBudget() -> Bool {
            deadline.timeIntervalSinceNow > minStepBudget
        }

        guard hasRemainingBudget() else {
            return .fallbackToRaw(text: trimmedRaw, reason: .timedOut)
        }

        let initialCredential: KeyboardStoredCredential
        do {
            initialCredential = try await credentialManager.validCredential(
                for: account.accountID,
                provider: account.provider,
                region: account.region,
                deadline: deadline,
                minimumRemaining: minStepBudget,
            )
        } catch KeyboardCredentialError.signInExpired, KeyboardCredentialError.signInRequired {
            return .fallbackToRaw(text: trimmedRaw, reason: .authExpired)
        } catch {
            return .fallbackToRaw(text: trimmedRaw, reason: Self.classify(error: error))
        }

        guard hasRemainingBudget() else {
            return .fallbackToRaw(text: trimmedRaw, reason: .timedOut)
        }

        let plan = KeyboardModelRouter.selectPlan(
            for: account,
            audioByteCount: wavAudioData?.count ?? 0,
            audioDurationSeconds: audioDurationSeconds,
            hasKWWKCredentials: initialCredential.kwwkCredentials != nil,
        )

        let audioPayload = plan.usesNativeAudio ? wavAudioData : nil
        let firstAttempt = await executeUntilDeadline(
            deadline: deadline,
            minStepBudget: minStepBudget,
            plan: plan,
            account: account,
            credential: initialCredential,
            rawTranscript: trimmedRaw,
            wavAudioData: audioPayload,
        )

        switch firstAttempt {
        case let .success(text):
            return .polished(text)

        case let .failure(reason):
            // Only HTTP 401 maps to `.authExpired`; HTTP 403 maps to `.quotaOrRateLimited` and never refreshes or wipes Keychain.
            if reason == .authExpired,
               account.provider.isRefreshingOAuth,
               let oldAccess = initialCredential.tokens?.access
            {
                guard hasRemainingBudget() else {
                    return .fallbackToRaw(text: trimmedRaw, reason: .timedOut)
                }

                let refreshed: KeyboardStoredCredential
                do {
                    refreshed = try await credentialManager.validCredential(
                        for: account.accountID,
                        provider: account.provider,
                        region: account.region,
                        replacing: oldAccess,
                        deadline: deadline,
                        minimumRemaining: minStepBudget,
                    )
                } catch KeyboardCredentialError.signInExpired, KeyboardCredentialError.signInRequired {
                    return .fallbackToRaw(text: trimmedRaw, reason: .authExpired)
                } catch {
                    return .fallbackToRaw(text: trimmedRaw, reason: Self.classify(error: error))
                }

                guard hasRemainingBudget() else {
                    return .fallbackToRaw(text: trimmedRaw, reason: .timedOut)
                }

                let retryAttempt = await executeUntilDeadline(
                    deadline: deadline,
                    minStepBudget: minStepBudget,
                    plan: plan,
                    account: account,
                    credential: refreshed,
                    rawTranscript: trimmedRaw,
                    wavAudioData: audioPayload,
                )
                if case let .success(text) = retryAttempt {
                    return .polished(text)
                }
                if case let .failure(retryReason) = retryAttempt {
                    return .fallbackToRaw(text: trimmedRaw, reason: retryReason)
                }
            }

            // If multimodal audio upload failed (for example payload rejected) and we have system raw text,
            // fall back immediately to raw text without blocking the user.
            return .fallbackToRaw(text: trimmedRaw, reason: reason)
        }
    }

    // MARK: - Execution & Wire Encoding

    private enum ExecutionResult {
        case success(String)
        case failure(KeyboardPolishFailureReason)
    }

    private func executeUntilDeadline(
        deadline: Date,
        minStepBudget: TimeInterval,
        plan: KeyboardExecutionPlan,
        account: KeyboardSubscriptionAccount,
        credential: KeyboardStoredCredential,
        rawTranscript: String,
        wavAudioData: Data?,
    ) async -> ExecutionResult {
        let remaining = deadline.timeIntervalSinceNow
        guard remaining > minStepBudget else {
            return .failure(.timedOut)
        }
        let timeoutNanos = UInt64(max(0.01, remaining) * 1_000_000_000)
        return await withTaskGroup(of: ExecutionResult.self) { group in
            group.addTask {
                await self.performRequest(
                    plan: plan,
                    account: account,
                    credential: credential,
                    rawTranscript: rawTranscript,
                    wavAudioData: wavAudioData,
                    requestTimeout: remaining,
                )
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: timeoutNanos)
                return .failure(.timedOut)
            }
            let first = await group.next() ?? .failure(.timedOut)
            group.cancelAll()
            return first
        }
    }

    private func performRequest(
        plan: KeyboardExecutionPlan,
        account: KeyboardSubscriptionAccount,
        credential: KeyboardStoredCredential,
        rawTranscript: String,
        wavAudioData: Data?,
        requestTimeout: TimeInterval,
    ) async -> ExecutionResult {
        guard let token = credential.tokens?.access, !token.isEmpty else {
            return .failure(.authExpired)
        }
        var request: URLRequest
        do {
            request = try Self.buildRequest(
                plan: plan,
                account: account,
                credential: credential,
                token: token,
                rawTranscript: rawTranscript,
                wavAudioData: wavAudioData,
            )
            request.timeoutInterval = max(0.05, requestTimeout)
        } catch {
            return .failure(.serverError)
        }

        do {
            let (data, http) = try await httpExecutor(request)
            guard (200 ..< 300).contains(http.statusCode) else {
                return .failure(Self.classify(statusCode: http.statusCode))
            }
            if let embeddedError = Self.embeddedErrorReason(in: data, wire: plan.wireProtocol) {
                return .failure(embeddedError)
            }
            guard let parsed = Self.extractText(from: data, wire: plan.wireProtocol),
                  let cleaned = Self.sanitizeOutput(parsed)
            else {
                return .failure(.emptyOutput)
            }
            return .success(cleaned)
        } catch is CancellationError {
            return .failure(.timedOut)
        } catch {
            return .failure(Self.classify(error: error))
        }
    }

    static func buildRequest(
        plan: KeyboardExecutionPlan,
        account: KeyboardSubscriptionAccount,
        credential: KeyboardStoredCredential,
        token: String,
        rawTranscript: String,
        wavAudioData: Data?,
    ) throws -> URLRequest {
        let url = endpointURL(for: plan, account: account, credential: credential)
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let headers = providerHeaders(for: plan, account: account, credential: credential, token: token)
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }

        let bodyObject: [String: Any]
        switch plan.wireProtocol {
        case .googleInteractions:
            request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
            var parts: [[String: Any]] = []
            if let wavAudioData, !wavAudioData.isEmpty {
                parts.append([
                    "type": "audio",
                    "mime_type": "audio/wav",
                    "data": wavAudioData.base64EncodedString(),
                ])
                let hint = rawTranscript.isEmpty
                    ? "Transcribe and polish the spoken audio."
                    : "Transcribe and polish the spoken audio. Draft reference: \(rawTranscript)"
                parts.append(["type": "text", "text": hint])
            } else {
                parts.append(["type": "text", "text": rawTranscript])
            }
            var payload: [String: Any] = [
                "model": plan.modelIdentifier,
                "store": false,
                "stream": true,
                "system_instruction": wavAudioData != nil ? audioTranscribeSystemPrompt : textPolishSystemPrompt,
                "input": [
                    ["type": "user_input", "content": parts],
                ],
                "generation_config": [
                    "max_output_tokens": 1024,
                ],
            ]
            if plan.lowReasoningEffort,
               let thinkingLevel = KeyboardModelRouter.googleThinkingLevel(for: plan.modelIdentifier)
            {
                var genConfig = payload["generation_config"] as? [String: Any] ?? [:]
                genConfig["thinking_level"] = thinkingLevel
                payload["generation_config"] = genConfig
            }
            bodyObject = payload

        case .anthropicMessages:
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            var systemBlocks: [[String: Any]] = []
            if plan.provider == .claude {
                systemBlocks.append([
                    "type": "text",
                    "text": "You are Claude Code, Anthropic's official CLI for Claude.",
                ])
            }
            systemBlocks.append([
                "type": "text",
                "text": textPolishSystemPrompt,
            ])
            var payload: [String: Any] = [
                "model": plan.modelIdentifier,
                "max_tokens": 1024,
                "stream": false,
                "system": systemBlocks,
                "messages": [
                    ["role": "user", "content": rawTranscript],
                ],
            ]
            if plan.provider == .kimiCode, plan.lowReasoningEffort {
                // Aligned 1:1 with kwwk AnthropicProvider + kimi-coding forceAdaptiveThinking:
                // adaptive thinking with low effort and max_tokens >= 2048 avoids budget_tokens == max_tokens 400s.
                payload["max_tokens"] = 4096
                payload["thinking"] = ["type": "adaptive", "display": "summarized"]
                payload["output_config"] = ["effort": "low"]
            }
            bodyObject = payload

        case .openAIResponses:
            request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
            var payload: [String: Any] = [
                "model": plan.modelIdentifier,
                "store": false,
                "stream": true,
                "instructions": textPolishSystemPrompt,
                "input": [
                    ["type": "message", "role": "user", "content": rawTranscript],
                ],
            ]
            if plan.lowReasoningEffort, KeyboardModelRouter.isOpenAIReasoningModel(plan.modelIdentifier) {
                payload["reasoning"] = ["effort": "low"]
            }
            bodyObject = payload

        case .openAIChatCompletions:
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            let userContent: Any
            if let wavAudioData, !wavAudioData.isEmpty, plan.usesNativeAudio {
                var contentParts: [[String: Any]] = [
                    [
                        "type": "input_audio",
                        "input_audio": [
                            "data": wavAudioData.base64EncodedString(),
                            "format": "wav",
                        ],
                    ],
                ]
                let hint = rawTranscript.isEmpty
                    ? "Transcribe and polish this spoken audio."
                    : "Transcribe and polish this spoken audio. Draft reference: \(rawTranscript)"
                contentParts.append(["type": "text", "text": hint])
                userContent = contentParts
            } else {
                userContent = rawTranscript
            }
            let payload: [String: Any] = [
                "model": plan.modelIdentifier,
                "stream": false,
                "max_tokens": 1024,
                "messages": [
                    ["role": "system", "content": wavAudioData != nil && plan.usesNativeAudio ? audioTranscribeSystemPrompt : textPolishSystemPrompt],
                    ["role": "user", "content": userContent],
                ],
            ]
            bodyObject = payload

        case .traeUtilsChat:
            // Aligned 1:1 with kwwk TraeWire.mend for /api/agent/v3/llm_utils_chat.
            request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
            let traeMessages: [[String: Any]] = [
                [
                    "role": "system",
                    "content": [["type": "text", "text": textPolishSystemPrompt]],
                ],
                [
                    "role": "user",
                    "content": [["type": "text", "text": rawTranscript]],
                ],
            ]
            bodyObject = [
                "app_id": "6eefa01c-1036-4c7e-9ca5-d891f63bfcd8",
                "app_version_code": 20260820,
                "function": "solo_work_remote",
                "model": plan.modelIdentifier,
                "config_name": plan.modelIdentifier,
                "stream": true,
                "messages": traeMessages,
            ]
        }

        request.httpBody = try JSONSerialization.data(withJSONObject: bodyObject, options: [.sortedKeys, .withoutEscapingSlashes])
        return request
    }

    private static func isChinaKimi(account: KeyboardSubscriptionAccount, credential: KeyboardStoredCredential) -> Bool {
        if credential.kwwkStoreID == "kimi-coding" { return true }
        if credential.kwwkStoreID == "kimi-coding-ai" { return false }
        return account.region?.lowercased() == "china"
    }

    private static func isChinaZAI(account: KeyboardSubscriptionAccount, credential: KeyboardStoredCredential) -> Bool {
        if credential.kwwkStoreID == "zai-coding-cn" { return true }
        if credential.kwwkStoreID == "zai" { return false }
        return account.region?.lowercased() == "china"
    }

    private static func isChinaWorkBuddy(account: KeyboardSubscriptionAccount, credential: KeyboardStoredCredential) -> Bool {
        account.region?.lowercased() == "china" || credential.kwwkStoreID == "workbuddy"
    }

    private static func isChinaTrae(account: KeyboardSubscriptionAccount, credential: KeyboardStoredCredential) -> Bool {
        if credential.kwwkStoreID == "trae" { return true }
        if credential.kwwkStoreID == "trae-intl" { return false }
        return account.region?.lowercased() == "china"
    }

    static func endpointURL(
        for plan: KeyboardExecutionPlan,
        account: KeyboardSubscriptionAccount,
        credential: KeyboardStoredCredential,
    ) -> URL {
        switch plan.provider {
        case .googleAIUltra:
            return URL(string: "https://generativelanguage.googleapis.com/v1beta/interactions:createPerUserQuota")!
        case .claude:
            // Verified against kwwk ProviderVariants.anthropicOAuth + AnthropicProvider.messagesURL (no ?beta=true).
            return URL(string: "https://api.anthropic.com/v1/messages")!
        case .chatGPT:
            return URL(string: "https://api.openai.com/v1/responses")!
        case .openRouter:
            return URL(string: "https://openrouter.ai/api/v1/chat/completions")!
        case .kimiCode:
            let isChina = isChinaKimi(account: account, credential: credential)
            if plan.wireProtocol == .anthropicMessages {
                return URL(string: isChina ? "https://api.kimi.com/coding/v1/messages" : "https://api.kimi.ai/coding/v1/messages")!
            }
            return URL(string: isChina ? "https://api.kimi.com/coding/v1/responses" : "https://api.kimi.ai/coding/v1/responses")!
        case .githubCopilot:
            let rawEndpoint = credential.kwwkCredentials?.extras["endpoint"]?.stringValue?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let base = ((rawEndpoint?.isEmpty == false) ? rawEndpoint! : "https://api.individual.githubcopilot.com")
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if plan.wireProtocol == .anthropicMessages {
                return URL(string: "\(base)/v1/messages")!
            }
            if plan.wireProtocol == .openAIResponses {
                return URL(string: "\(base)/responses")!
            }
            return URL(string: "\(base)/chat/completions")!
        case .xai:
            return URL(string: "https://api.x.ai/v1/chat/completions")!
        case .openCodeGo:
            return URL(string: plan.wireProtocol == .openAIResponses
                ? "https://opencode.ai/inference/go/openai/v1/responses"
                : "https://opencode.ai/inference/go/openai/v1/chat/completions")!
        case .openCodeZen:
            return URL(string: plan.wireProtocol == .anthropicMessages
                ? "https://opencode.ai/inference/anthropic/v1/messages"
                : "https://opencode.ai/inference/openai/v1/chat/completions")!
        case .zai:
            let isChina = isChinaZAI(account: account, credential: credential)
            return URL(string: isChina
                ? "https://open.bigmodel.cn/api/coding/paas/v4/chat/completions"
                : "https://api.z.ai/api/coding/paas/v4/chat/completions")!
        case .workBuddy:
            let isChina = isChinaWorkBuddy(account: account, credential: credential)
            return URL(string: isChina
                ? "https://copilot.tencent.com/v2/chat/completions"
                : "https://www.workbuddy.ai/v2/chat/completions")!
        case .trae:
            let isChina = isChinaTrae(account: account, credential: credential)
            return URL(string: isChina
                ? "https://trae-api-cn.mchost.guru/api/agent/v3/llm_utils_chat"
                : "https://core-normal.trae.ai/api/agent/v3/llm_utils_chat")!
        case .raccoon:
            return URL(string: "https://xiaohuanxiong.com/api/web/llm/v2/chat/completions")!
        case .fireworksNexus:
            return URL(string: plan.wireProtocol == .anthropicMessages
                ? "https://api.fireworks.ai/inference/v1/messages"
                : "https://api.fireworks.ai/inference/v1/chat/completions")!
        }
    }

    private static func providerHeaders(
        for plan: KeyboardExecutionPlan,
        account: KeyboardSubscriptionAccount,
        credential: KeyboardStoredCredential,
        token: String,
    ) -> [String: String] {
        var headers: [String: String] = ["Authorization": "Bearer \(token)"]
        let extras = credential.kwwkCredentials?.extras ?? [:]

        func trimmedExtra(_ key: String) -> String? {
            guard let raw = extras[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty
            else { return nil }
            return raw
        }

        switch plan.provider {
        case .claude:
            headers["anthropic-version"] = "2023-06-01"
            headers["anthropic-beta"] = "claude-code-20250219,oauth-2025-04-20"
            headers["user-agent"] = "claude-cli/2.1.358"
            headers["x-app"] = "cli"
        case .openRouter:
            headers["HTTP-Referer"] = "https://flowdown.ai"
            headers["X-OpenRouter-Title"] = "FlowDown"
            headers["X-OpenRouter-Categories"] = "general-chat,personal-agent"
            headers["User-Agent"] = appUserAgent
        case .kimiCode:
            if plan.wireProtocol == .anthropicMessages {
                headers["anthropic-version"] = "2023-06-01"
                headers["User-Agent"] = "KimiCLI/1.5"
            } else {
                headers["User-Agent"] = appUserAgent
            }
        case .githubCopilot:
            headers["editor-version"] = "vscode/1.107.0"
            headers["editor-plugin-version"] = "copilot-chat/0.35.0"
            headers["user-agent"] = "GitHubCopilotChat/0.35.0"
            headers["copilot-integration-id"] = "vscode-chat"
            headers["x-initiator"] = "user"
            headers["openai-intent"] = "conversation-edits"
            if plan.wireProtocol == .anthropicMessages {
                headers["anthropic-version"] = "2023-06-01"
            }
        case .openCodeGo, .openCodeZen:
            headers["User-Agent"] = appUserAgent
            headers["x-opencode-session"] = UUID().uuidString.lowercased()
            if plan.wireProtocol == .anthropicMessages {
                headers["anthropic-version"] = "2023-06-01"
            }
        case .fireworksNexus:
            if plan.wireProtocol == .anthropicMessages {
                headers["anthropic-version"] = "2023-06-01"
            }
        case .workBuddy:
            let isChina = isChinaWorkBuddy(account: account, credential: credential)
            let reqID = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            headers["X-Product"] = "SaaS"
            headers["X-IDE-Type"] = "WorkBuddy"
            headers["User-Agent"] = "WorkBuddy/5.5.6"
            headers["X-Requested-With"] = "XMLHttpRequest"
            headers["X-Agent-Intent"] = "craft"
            headers["X-Agent-Purpose"] = "conversation"
            headers["X-IDE-Name"] = "WorkBuddy"
            headers["X-IDE-Version"] = "5.5.6"
            headers["X-User-Id"] = trimmedExtra("uid") ?? ""
            headers["X-Domain"] = trimmedExtra("domain") ?? (isChina ? "copilot.tencent.com" : "www.workbuddy.ai")
            headers["X-Conversation-Message-ID"] = reqID
            headers["X-Request-ID"] = reqID
            headers["X-Conversation-Request-ID"] = reqID
            if !isChina { headers["X-Agent-Type"] = "main" }
            if let enterprise = trimmedExtra("enterpriseId") {
                headers["X-Enterprise-Id"] = enterprise
                headers["X-Tenant-Id"] = enterprise
            }
        case .trae:
            let userID = trimmedExtra("userId") ?? ""
            let machineID = trimmedExtra("machineId") ?? SHA256.hash(data: Data((userID.isEmpty ? token : userID).utf8))
                .prefix(16).map { String(format: "%02x", $0) }.joined()
            let deviceID = trimmedExtra("checkinDeviceId") ?? machineID
            var bytes = [UInt8](repeating: 0, count: 16)
            _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
            let trace = bytes.map { String(format: "%02x", $0) }.joined()
            #if os(iOS)
                let os = ProcessInfo.processInfo.operatingSystemVersion
                let osVersion = "iOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
            #else
                let osVersion = "iOS 18.5.0"
            #endif
            headers["Authorization"] = "Cloud-IDE-JWT \(token)"
            headers["X-Ide-Token"] = token
            headers["X-Cloudide-Token"] = token
            headers["x-uid"] = userID
            headers["x-machine-id"] = machineID
            headers["x-device-id"] = deviceID
            headers["x-custom-trace-id"] = trace
            headers["x-flow-traceparent"] = "04-\(trace)-\(trace.prefix(16))-01"
            headers["x-plugin-channel"] = "icube-ai"
            headers["x-app-id"] = "6eefa01c-1036-4c7e-9ca5-d891f63bfcd8"
            headers["x-device-type"] = "ios"
            headers["x-device-cpu"] = "arm64"
            headers["x-os-version"] = osVersion
            headers["x-ide-version-type"] = "stable"
            headers["x-app-version"] = "0.1.61"
            headers["x-ide-version"] = "0.1.61"
            headers["x-app-version-code"] = "20260820"
            headers["x-ide-version-code"] = "20260820"
            headers["request-traffic-type"] = "prod"
            headers["User-Agent"] = "Trae/0.1.61"
        case .raccoon:
            headers["X-Raccoon-Language"] = "zh"
            headers["X-Client-Platform"] = "desktop-windows"
            headers["X-Org-Code"] = trimmedExtra("officeIdentity") ?? ""
        case .chatGPT, .googleAIUltra, .xai, .zai:
            break
        }
        return headers
    }

    // MARK: - Response Parsing

    static func extractText(from data: Data, wire: KeyboardExecutionPlan.WireProtocol) -> String? {
        switch wire {
        case .googleInteractions:
            return parseGoogleInteractionsSSE(data)
        case .anthropicMessages:
            return parseAnthropicResponse(data)
        case .openAIResponses:
            return parseOpenAIResponses(data)
        case .openAIChatCompletions:
            return parseOpenAIChatCompletions(data)
        case .traeUtilsChat:
            return parseTraeUtilsChatSSE(data)
        }
    }

    /// Inspects HTTP 200 JSON / SSE payloads for embedded provider errors (such as OpenRouter `{"error": ...}`
    /// or Trae `event: error` / non-200 `statusCodeValue`), returning the classified failure reason instead of
    /// empty or partial output.
    static func embeddedErrorReason(
        in data: Data,
        wire: KeyboardExecutionPlan.WireProtocol,
    ) -> KeyboardPolishFailureReason? {
        if let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            if let rawError = root["error"], !(rawError is NSNull) {
                return classifyEmbeddedError(rawError)
            }
            if wire == .openAIChatCompletions,
               let choices = root["choices"] as? [[String: Any]],
               let first = choices.first,
               (first["finish_reason"] as? String) == "error"
            {
                return classifyEmbeddedError(first["error"] ?? root)
            }
            if wire == .traeUtilsChat,
               let status = (root["statusCodeValue"] as? NSNumber)?.intValue,
               status != 200
            {
                return classify(statusCode: status)
            }
            return nil
        }

        let raw = String(decoding: data, as: UTF8.self)
        for event in sseEvents(from: raw) {
            guard let obj = (try? JSONSerialization.jsonObject(with: Data(event.data.utf8))) as? [String: Any] else {
                continue
            }
            switch wire {
            case .openAIChatCompletions:
                if let rawError = obj["error"], !(rawError is NSNull) {
                    return classifyEmbeddedError(rawError)
                }
                if let choices = obj["choices"] as? [[String: Any]],
                   let first = choices.first,
                   (first["finish_reason"] as? String) == "error"
                {
                    return classifyEmbeddedError(first["error"] ?? obj)
                }
            case .openAIResponses:
                let type = (obj["type"] as? String) ?? event.event
                if type == "response.failed" || type == "response.error" || type == "error" {
                    let payload = obj["error"] ?? (obj["response"] as? [String: Any])?["error"] ?? obj
                    return classifyEmbeddedError(payload)
                }
            case .googleInteractions:
                let eventType = (obj["event_type"] as? String) ?? event.event
                if eventType == "error" {
                    return classifyEmbeddedError(obj["error"] ?? obj)
                }
            case .traeUtilsChat:
                if let status = (obj["statusCodeValue"] as? NSNumber)?.intValue, status != 200 {
                    return classify(statusCode: status)
                }
                if event.event == "error" {
                    return classifyEmbeddedError(obj)
                }
            case .anthropicMessages:
                if (obj["type"] as? String) == "error" {
                    return classifyEmbeddedError(obj["error"] ?? obj)
                }
            }
        }
        return nil
    }

    private static func classifyEmbeddedError(_ errorValue: Any) -> KeyboardPolishFailureReason {
        var textParts: [String] = []
        if let dict = errorValue as? [String: Any] {
            let numericCode: Int? = if let num = dict["code"] as? NSNumber, CFBooleanGetTypeID() != CFGetTypeID(num) {
                num.intValue
            } else if let str = dict["code"] as? String {
                Int(str.trimmingCharacters(in: .whitespacesAndNewlines))
            } else {
                nil
            }
            if let numericCode, (400 ..< 600).contains(numericCode) {
                return classify(statusCode: numericCode)
            }
            for key in ["type", "code", "message", "msg"] {
                if let text = dict[key] as? String, !text.isEmpty {
                    textParts.append(text.lowercased())
                }
            }
        } else if let text = errorValue as? String, !text.isEmpty {
            textParts.append(text.lowercased())
        }
        let combined = textParts.joined(separator: " ")
        let quotaMarkers = ["rate_limit", "rate limit", "too many requests", "quota", "insufficient", "credits", "balance", "limit_exceeded"]
        if quotaMarkers.contains(where: combined.contains) {
            return .quotaOrRateLimited
        }
        if combined.contains("timeout") || combined.contains("timed out") {
            return .timedOut
        }
        return .serverError
    }

    private static func parseGoogleInteractionsSSE(_ data: Data) -> String? {
        let raw = String(decoding: data, as: UTF8.self)
        var collected = ""
        var completedText: String?
        for event in sseEvents(from: raw) {
            guard let obj = (try? JSONSerialization.jsonObject(with: Data(event.data.utf8))) as? [String: Any] else {
                continue
            }
            let eventType = (obj["event_type"] as? String) ?? event.event
            switch eventType {
            case "step.delta", "content.delta":
                if let delta = obj["delta"] as? [String: Any] {
                    let deltaType = (delta["type"] as? String)?.lowercased()
                    if deltaType == "text" || deltaType == nil,
                       let text = delta["text"] as? String
                    {
                        collected += text
                    }
                } else if let text = obj["text"] as? String {
                    collected += text
                }
            case "interaction.completed", "interaction.complete":
                if let interaction = obj["interaction"] as? [String: Any],
                   let extracted = extractGoogleInteractionOutputs(interaction)
                {
                    completedText = extracted
                } else if let extracted = extractGoogleInteractionOutputs(obj) {
                    completedText = extracted
                }
            case "error":
                return nil
            default:
                break
            }
        }
        if !collected.isEmpty { return collected }
        if let completedText, !completedText.isEmpty { return completedText }
        // Non-streaming JSON fallback
        if let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            if let rawError = root["error"], !(rawError is NSNull) { return nil }
            if let interaction = root["interaction"] as? [String: Any],
               let extracted = extractGoogleInteractionOutputs(interaction)
            {
                return extracted
            }
            return extractGoogleInteractionOutputs(root)
        }
        return nil
    }

    private static func extractGoogleInteractionOutputs(_ container: [String: Any]) -> String? {
        var pieces: [String] = []
        if let outputs = container["outputs"] as? [[String: Any]] {
            for output in outputs {
                let type = (output["type"] as? String)?.lowercased()
                if type == "thought" || type == "thought_summary" { continue }
                if let text = output["text"] as? String, !text.isEmpty {
                    pieces.append(text)
                } else if let content = output["content"] as? [[String: Any]] {
                    for part in content {
                        if (part["type"] as? String)?.lowercased() == "text",
                           let text = part["text"] as? String, !text.isEmpty
                        {
                            pieces.append(text)
                        }
                    }
                }
            }
        }
        if pieces.isEmpty, let steps = container["steps"] as? [[String: Any]] {
            for step in steps where (step["type"] as? String) == "model_output" {
                if let content = step["content"] as? [[String: Any]] {
                    for part in content {
                        if (part["type"] as? String) == "text",
                           let text = part["text"] as? String, !text.isEmpty
                        {
                            pieces.append(text)
                        }
                    }
                }
            }
        }
        return pieces.isEmpty ? nil : pieces.joined()
    }

    private static func parseAnthropicResponse(_ data: Data) -> String? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              (root["error"] == nil || root["error"] is NSNull),
              let content = root["content"] as? [[String: Any]]
        else { return nil }
        let pieces = content.compactMap { block -> String? in
            guard (block["type"] as? String) == "text" else { return nil }
            return block["text"] as? String
        }
        return pieces.isEmpty ? nil : pieces.joined()
    }

    private static func parseOpenAIResponses(_ data: Data) -> String? {
        let raw = String(decoding: data, as: UTF8.self)
        var deltas = ""
        var completedText: String?
        for event in sseEvents(from: raw) {
            guard let obj = (try? JSONSerialization.jsonObject(with: Data(event.data.utf8))) as? [String: Any],
                  let type = (obj["type"] as? String) ?? (event.event.isEmpty ? nil : event.event)
            else { continue }
            if type == "response.output_text.delta", let delta = obj["delta"] as? String {
                deltas += delta
            } else if type == "response.output_text.done", let text = obj["text"] as? String, deltas.isEmpty {
                completedText = text
            } else if type == "response.completed", let response = obj["response"] as? [String: Any] {
                if let extracted = extractResponsesObjectText(response) {
                    completedText = extracted
                }
            } else if type == "response.failed" || type == "response.error" || type == "error" {
                return nil
            }
        }
        if !deltas.isEmpty { return deltas }
        if let completedText, !completedText.isEmpty { return completedText }
        if let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            if let rawError = root["error"], !(rawError is NSNull) { return nil }
            return extractResponsesObjectText(root)
        }
        return nil
    }

    private static func extractResponsesObjectText(_ obj: [String: Any]) -> String? {
        if let direct = obj["output_text"] as? String, !direct.isEmpty { return direct }
        guard let output = obj["output"] as? [[String: Any]] else { return nil }
        var pieces: [String] = []
        for item in output where (item["type"] as? String) == "message" {
            for content in (item["content"] as? [[String: Any]]) ?? [] {
                if let text = content["text"] as? String {
                    pieces.append(text)
                }
            }
        }
        return pieces.isEmpty ? nil : pieces.joined()
    }

    private static func parseOpenAIChatCompletions(_ data: Data) -> String? {
        if let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            if let rawError = root["error"], !(rawError is NSNull) { return nil }
            if let choices = root["choices"] as? [[String: Any]],
               let first = choices.first
            {
                if (first["finish_reason"] as? String) == "error" { return nil }
                if let message = first["message"] as? [String: Any] {
                    if let text = message["content"] as? String { return text }
                    if let parts = message["content"] as? [[String: Any]] {
                        let texts = parts.compactMap { $0["text"] as? String }
                        if !texts.isEmpty { return texts.joined() }
                    }
                }
            }
        }
        let raw = String(decoding: data, as: UTF8.self)
        var deltas = ""
        for event in sseEvents(from: raw) {
            guard let obj = (try? JSONSerialization.jsonObject(with: Data(event.data.utf8))) as? [String: Any] else {
                continue
            }
            if let rawError = obj["error"], !(rawError is NSNull) { return nil }
            guard let choices = obj["choices"] as? [[String: Any]],
                  let first = choices.first
            else { continue }
            if (first["finish_reason"] as? String) == "error" { return nil }
            if let delta = first["delta"] as? [String: Any],
               let content = delta["content"] as? String
            {
                deltas += content
            }
        }
        return deltas.isEmpty ? nil : deltas
    }

    private static func parseTraeUtilsChatSSE(_ data: Data) -> String? {
        let raw = String(decoding: data, as: UTF8.self)
        var collected = ""
        for event in sseEvents(from: raw) {
            guard let obj = (try? JSONSerialization.jsonObject(with: Data(event.data.utf8))) as? [String: Any] else {
                continue
            }
            if let status = (obj["statusCodeValue"] as? NSNumber)?.intValue, status != 200 {
                return nil
            }
            let name = (event.event.isEmpty || event.event == "message") ? "output" : event.event
            switch name {
            case "error":
                return nil
            case "output":
                if let text = obj["response"] as? String, !text.isEmpty {
                    collected += text
                }
            case "done":
                return collected.isEmpty ? nil : collected
            default:
                break
            }
        }
        if !collected.isEmpty { return collected }
        if let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            if let status = (root["statusCodeValue"] as? NSNumber)?.intValue, status != 200 { return nil }
            if let rawError = root["error"], !(rawError is NSNull) { return nil }
            if let text = root["response"] as? String, !text.isEmpty { return text }
        }
        return nil
    }

    private static func sseEvents(from raw: String) -> [(event: String, data: String)] {
        var results: [(event: String, data: String)] = []
        var currentEvent = ""
        var currentDataLines: [String] = []

        func flush() {
            guard !currentDataLines.isEmpty else { return }
            let payload = currentDataLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            currentDataLines.removeAll(keepingCapacity: true)
            guard !payload.isEmpty, payload != "[DONE]" else { return }
            results.append((event: currentEvent, data: payload))
        }

        let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        for line in normalized.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                flush()
                currentEvent = ""
                continue
            }
            if trimmed.hasPrefix(":") { continue }
            if trimmed.hasPrefix("event:") {
                flush()
                currentEvent = String(trimmed.dropFirst(6)).trimmingCharacters(in: .whitespaces)
                continue
            }
            if trimmed.hasPrefix("data:") {
                let piece = String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                if !currentDataLines.isEmpty {
                    let existing = currentDataLines.joined(separator: "\n")
                    if (try? JSONSerialization.jsonObject(with: Data(existing.utf8))) != nil {
                        flush()
                    }
                }
                currentDataLines.append(piece)
            }
        }
        flush()
        return results
    }

    static func sanitizeOutput(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return trimmed
    }

    static func classify(statusCode: Int) -> KeyboardPolishFailureReason {
        switch statusCode {
        case 401: .authExpired
        case 402, 403, 429: .quotaOrRateLimited
        case 408, 504: .timedOut
        default: .serverError
        }
    }

    private static func classify(error: Error) -> KeyboardPolishFailureReason {
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed, .cannotFindHost, .cannotConnectToHost:
                return .offline
            case .timedOut:
                return .timedOut
            default:
                return .serverError
            }
        }
        return .serverError
    }
}
