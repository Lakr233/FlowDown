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

        let initialCredential: KeyboardStoredCredential
        do {
            initialCredential = try await credentialManager.validCredential(
                for: account.accountID,
                provider: account.provider,
                region: account.region,
            )
        } catch KeyboardCredentialError.signInExpired, KeyboardCredentialError.signInRequired {
            return .fallbackToRaw(text: trimmedRaw, reason: .authExpired)
        } catch {
            return .fallbackToRaw(text: trimmedRaw, reason: Self.classify(error: error))
        }

        let plan = KeyboardModelRouter.selectPlan(
            for: account,
            audioByteCount: wavAudioData?.count ?? 0,
            audioDurationSeconds: audioDurationSeconds,
            hasKWWKCredentials: initialCredential.kwwkCredentials != nil,
        )

        let audioPayload = plan.usesNativeAudio ? wavAudioData : nil
        let firstAttempt = await executeWithTimeout(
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
            if reason == .authExpired, account.provider.isRefreshingOAuth, let oldAccess = initialCredential.tokens?.access {
                if let refreshed = try? await credentialManager.validCredential(
                    for: account.accountID,
                    provider: account.provider,
                    region: account.region,
                    replacing: oldAccess,
                ) {
                    let retryAttempt = await executeWithTimeout(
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

    private func executeWithTimeout(
        plan: KeyboardExecutionPlan,
        account: KeyboardSubscriptionAccount,
        credential: KeyboardStoredCredential,
        rawTranscript: String,
        wavAudioData: Data?,
    ) async -> ExecutionResult {
        let timeoutNanos = UInt64(max(0.1, timeoutSeconds) * 1_000_000_000)
        return await withTaskGroup(of: ExecutionResult.self) { group in
            group.addTask {
                await self.performRequest(
                    plan: plan,
                    account: account,
                    credential: credential,
                    rawTranscript: rawTranscript,
                    wavAudioData: wavAudioData,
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
    ) async -> ExecutionResult {
        guard let token = credential.tokens?.access, !token.isEmpty else {
            return .failure(.authExpired)
        }
        let request: URLRequest
        do {
            request = try Self.buildRequest(
                plan: plan,
                account: account,
                credential: credential,
                token: token,
                rawTranscript: rawTranscript,
                wavAudioData: wavAudioData,
            )
        } catch {
            return .failure(.serverError)
        }

        do {
            let (data, http) = try await httpExecutor(request)
            guard (200 ..< 300).contains(http.statusCode) else {
                return .failure(Self.classify(statusCode: http.statusCode))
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
            if plan.lowReasoningEffort {
                var genConfig = payload["generation_config"] as? [String: Any] ?? [:]
                genConfig["thinking_level"] = "minimal"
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
                payload["thinking"] = ["type": "enabled", "budget_tokens": 1024]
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
            if plan.lowReasoningEffort {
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
        }

        request.httpBody = try JSONSerialization.data(withJSONObject: bodyObject, options: [.sortedKeys, .withoutEscapingSlashes])
        return request
    }

    static func endpointURL(
        for plan: KeyboardExecutionPlan,
        account: KeyboardSubscriptionAccount,
        credential: KeyboardStoredCredential,
    ) -> URL {
        let isChina = (account.region?.lowercased() == "china")
            || (credential.kwwkStoreID == "kimi-coding")
            || (credential.kwwkStoreID == "zai-coding-cn")
            || (credential.kwwkStoreID == "workbuddy")
            || (credential.kwwkStoreID == "trae")

        switch plan.provider {
        case .googleAIUltra:
            return URL(string: "https://generativelanguage.googleapis.com/v1beta/interactions:createPerUserQuota")!
        case .claude:
            return URL(string: "https://api.anthropic.com/v1/messages")!
        case .chatGPT:
            return URL(string: "https://api.openai.com/v1/responses")!
        case .openRouter:
            return URL(string: "https://openrouter.ai/api/v1/chat/completions")!
        case .kimiCode:
            if plan.wireProtocol == .anthropicMessages {
                return URL(string: isChina ? "https://api.kimi.com/coding/v1/messages" : "https://api.kimi.ai/coding/v1/messages")!
            }
            return URL(string: isChina ? "https://api.kimi.com/coding/v1/responses" : "https://api.kimi.ai/coding/v1/responses")!
        case .githubCopilot:
            let base = (credential.kwwkCredentials?.extras["endpoint"]?.stringValue ?? "https://api.individual.githubcopilot.com")
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if plan.wireProtocol == .anthropicMessages {
                return URL(string: "\(base)/v1/messages")!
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
            return URL(string: isChina
                ? "https://open.bigmodel.cn/api/coding/paas/v4/chat/completions"
                : "https://api.z.ai/api/coding/paas/v4/chat/completions")!
        case .workBuddy:
            return URL(string: isChina
                ? "https://copilot.tencent.com/v2/chat/completions"
                : "https://www.workbuddy.ai/v2/chat/completions")!
        case .trae:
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
        let isChina = (account.region?.lowercased() == "china")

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
        case .kimiCode:
            if plan.wireProtocol == .anthropicMessages {
                headers["anthropic-version"] = "2023-06-01"
                headers["User-Agent"] = "KimiCLI/1.5"
            } else {
                headers["User-Agent"] = "FlowDown/6.0.6"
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
            headers["User-Agent"] = "FlowDown/6.0.6"
            headers["x-opencode-session"] = UUID().uuidString.lowercased()
            if plan.wireProtocol == .anthropicMessages {
                headers["anthropic-version"] = "2023-06-01"
            }
        case .fireworksNexus:
            if plan.wireProtocol == .anthropicMessages {
                headers["anthropic-version"] = "2023-06-01"
            }
        case .workBuddy:
            let reqID = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            headers["X-Product"] = "SaaS"
            headers["X-IDE-Type"] = "WorkBuddy"
            headers["User-Agent"] = "WorkBuddy/5.5.6"
            headers["X-Requested-With"] = "XMLHttpRequest"
            headers["X-Agent-Intent"] = "craft"
            headers["X-Agent-Purpose"] = "conversation"
            headers["X-IDE-Name"] = "WorkBuddy"
            headers["X-IDE-Version"] = "5.5.6"
            headers["X-User-Id"] = extras["uid"]?.stringValue ?? ""
            headers["X-Domain"] = extras["domain"]?.stringValue ?? (isChina ? "copilot.tencent.com" : "www.workbuddy.ai")
            headers["X-Conversation-Message-ID"] = reqID
            headers["X-Request-ID"] = reqID
            headers["X-Conversation-Request-ID"] = reqID
            if !isChina { headers["X-Agent-Type"] = "main" }
            if let enterprise = extras["enterpriseId"]?.stringValue, !enterprise.isEmpty {
                headers["X-Enterprise-Id"] = enterprise
                headers["X-Tenant-Id"] = enterprise
            }
        case .trae:
            let userID = extras["userId"]?.stringValue ?? ""
            let machineID = extras["machineId"]?.stringValue ?? SHA256.hash(data: Data((userID.isEmpty ? token : userID).utf8))
                .prefix(16).map { String(format: "%02x", $0) }.joined()
            let deviceID = extras["checkinDeviceId"]?.stringValue ?? machineID
            var bytes = [UInt8](repeating: 0, count: 16)
            _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
            let trace = bytes.map { String(format: "%02x", $0) }.joined()
            let os = ProcessInfo.processInfo.operatingSystemVersion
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
            headers["x-os-version"] = "iOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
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
            headers["X-Org-Code"] = extras["officeIdentity"]?.stringValue ?? ""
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
        }
    }

    private static func parseGoogleInteractionsSSE(_ data: Data) -> String? {
        let raw = String(decoding: data, as: UTF8.self)
        var collected = ""
        for payload in sseDataPayloads(from: raw) {
            guard let obj = (try? JSONSerialization.jsonObject(with: Data(payload.utf8))) as? [String: Any],
                  let eventType = obj["event_type"] as? String
            else { continue }
            if eventType == "step.delta",
               let delta = obj["delta"] as? [String: Any],
               (delta["type"] as? String) == "text",
               let text = delta["text"] as? String
            {
                collected += text
            }
        }
        if !collected.isEmpty { return collected }
        // Non-streaming JSON fallback
        if let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let outputs = root["outputs"] as? [[String: Any]]
        {
            let texts = outputs.compactMap { $0["text"] as? String }
            if !texts.isEmpty { return texts.joined() }
        }
        return nil
    }

    private static func parseAnthropicResponse(_ data: Data) -> String? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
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
        for payload in sseDataPayloads(from: raw) {
            guard let obj = (try? JSONSerialization.jsonObject(with: Data(payload.utf8))) as? [String: Any],
                  let type = obj["type"] as? String
            else { continue }
            if type == "response.output_text.delta", let delta = obj["delta"] as? String {
                deltas += delta
            } else if type == "response.output_text.done", let text = obj["text"] as? String, deltas.isEmpty {
                completedText = text
            } else if type == "response.completed", let response = obj["response"] as? [String: Any] {
                if let extracted = extractResponsesObjectText(response) {
                    completedText = extracted
                }
            }
        }
        if !deltas.isEmpty { return deltas }
        if let completedText, !completedText.isEmpty { return completedText }
        if let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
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
        if let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let choices = root["choices"] as? [[String: Any]],
           let first = choices.first,
           let message = first["message"] as? [String: Any]
        {
            if let text = message["content"] as? String { return text }
            if let parts = message["content"] as? [[String: Any]] {
                let texts = parts.compactMap { $0["text"] as? String }
                if !texts.isEmpty { return texts.joined() }
            }
        }
        let raw = String(decoding: data, as: UTF8.self)
        var deltas = ""
        for payload in sseDataPayloads(from: raw) {
            guard let obj = (try? JSONSerialization.jsonObject(with: Data(payload.utf8))) as? [String: Any],
                  let choices = obj["choices"] as? [[String: Any]],
                  let delta = choices.first?["delta"] as? [String: Any],
                  let content = delta["content"] as? String
            else { continue }
            deltas += content
        }
        return deltas.isEmpty ? nil : deltas
    }

    private static func sseDataPayloads(from raw: String) -> [String] {
        var results: [String] = []
        for line in raw.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("data:") else { continue }
            let payload = String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            if payload.isEmpty || payload == "[DONE]" { continue }
            results.append(payload)
        }
        return results
    }

    static func sanitizeOutput(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return trimmed
    }

    private static func classify(statusCode: Int) -> KeyboardPolishFailureReason {
        switch statusCode {
        case 401, 403: .authExpired
        case 429: .quotaOrRateLimited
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
