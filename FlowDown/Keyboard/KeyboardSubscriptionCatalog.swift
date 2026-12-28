import Foundation
import Storage

/// Exactly the 14 lightweight HTTP subscription providers supported in the iOS keyboard extension.
/// Heavy agent-protocol subscriptions (`cursor`, `devin`, `kiro`, `qoder`) are intentionally excluded
/// to stay strictly within keyboard memory budgets.
enum KeyboardSubscriptionProvider: String, CaseIterable, Sendable {
    case claude = "anthropic"
    case chatGPT = "chatgpt"
    case googleAIUltra = "google-ai-ultra"
    case kimiCode = "kimi-code"
    case openRouter = "openrouter"
    case githubCopilot = "github-copilot"
    case xai = "xai"
    case openCodeGo = "opencode-go"
    case openCodeZen = "opencode"
    case zai = "zai"
    case workBuddy = "workbuddy"
    case trae = "trae"
    case raccoon = "raccoon"
    case fireworksNexus = "fireworks-nexus"

    var title: String {
        switch self {
        case .claude: "Claude"
        case .chatGPT: "ChatGPT"
        case .googleAIUltra: "Google AI Ultra"
        case .kimiCode: "Kimi Code"
        case .openRouter: "OpenRouter"
        case .githubCopilot: "GitHub Copilot"
        case .xai: "xAI Grok"
        case .openCodeGo: "OpenCode Go"
        case .openCodeZen: "OpenCode Zen"
        case .zai: "Z.AI Coding Plan"
        case .workBuddy: "WorkBuddy"
        case .trae: "Trae"
        case .raccoon: "Raccoon"
        case .fireworksNexus: "Fireworks Nexus"
        }
    }

    var isRefreshingOAuth: Bool {
        switch self {
        case .claude, .chatGPT, .googleAIUltra, .kimiCode, .githubCopilot, .xai, .workBuddy, .trae, .raccoon:
            true
        case .openRouter, .openCodeGo, .openCodeZen, .zai, .fireworksNexus:
            false
        }
    }

    var supportsRegionSelection: Bool {
        switch self {
        case .kimiCode, .zai, .workBuddy, .trae:
            true
        default:
            false
        }
    }
}

enum KeyboardProcessingMode: Equatable, Sendable {
    case systemOnly
    case nativeAudio
    case textPolish
}

struct KeyboardSubscriptionAccount: Equatable, Identifiable, Sendable {
    let accountID: String
    let provider: KeyboardSubscriptionProvider
    let displayName: String
    let accountLabel: String
    let region: String?
    let models: [ManagedModelFile.Model]
    let processingMode: KeyboardProcessingMode

    var id: String { accountID }
}

enum KeyboardSubscriptionOption: Equatable, Identifiable, Sendable {
    case systemVoice
    case subscription(KeyboardSubscriptionAccount)

    var id: String {
        switch self {
        case .systemVoice: "system"
        case let .subscription(account): account.accountID
        }
    }

    var displayName: String {
        switch self {
        case .systemVoice:
            String(localized: "System Voice Only")
        case let .subscription(account):
            account.displayName
        }
    }

    var processingMode: KeyboardProcessingMode {
        switch self {
        case .systemVoice: .systemOnly
        case let .subscription(account): account.processingMode
        }
    }

    var isSystemOnly: Bool {
        if case .systemVoice = self { return true }
        return false
    }

    var account: KeyboardSubscriptionAccount? {
        if case let .subscription(account) = self { return account }
        return nil
    }
}

struct KeyboardSubscriptionScanResult: Equatable, Sendable {
    let accounts: [KeyboardSubscriptionAccount]
    let hasLockedCredentials: Bool

    var allOptions: [KeyboardSubscriptionOption] {
        [.systemVoice] + accounts.map(KeyboardSubscriptionOption.subscription)
    }
}

/// Scans `<group.wiki.qaq>/FlowDown/Models/Subscriptions/*.fdmm` and filters to signed-in accounts
/// belonging exclusively to the 14 lightweight HTTP providers.
enum KeyboardSubscriptionScanner {
    static func scanAccounts(
        directory: URL? = AppGroup.sharedSubscriptionAccountsURL,
        credentialStore: any KeyboardCredentialStoring = KeyboardKeychainCredentialStore.shared,
    ) -> KeyboardSubscriptionScanResult {
        let allFiles = loadManagedModelFiles(in: directory)
        guard !allFiles.isEmpty else {
            return KeyboardSubscriptionScanResult(accounts: [], hasLockedCredentials: false)
        }

        var eligible: [(file: ManagedModelFile, provider: KeyboardSubscriptionProvider)] = []
        var hasLockedCredentials = false

        for file in allFiles {
            guard let provider = KeyboardSubscriptionProvider(rawValue: file.provider) else { continue }
            do {
                guard let credential = try credentialStore.credential(for: file.objectId),
                      credential.tokens != nil
                else { continue }
                eligible.append((file, provider))
            } catch KeyboardCredentialError.deviceLocked {
                hasLockedCredentials = true
            } catch {
                continue
            }
        }

        let eligibleFiles = eligible.map(\.file)
        let accounts = eligible.map { item -> KeyboardSubscriptionAccount in
            let hostLabel = hostLabel(for: item.file, among: eligibleFiles, provider: item.provider)
            let subtitle = accountSubtitle(for: item.file, provider: item.provider)
            let mode = KeyboardModelRouter.preferredProcessingMode(for: item.provider, models: item.file.models)
            return KeyboardSubscriptionAccount(
                accountID: item.file.objectId,
                provider: item.provider,
                displayName: hostLabel,
                accountLabel: subtitle,
                region: item.file.account.region,
                models: item.file.models,
                processingMode: mode,
            )
        }

        return KeyboardSubscriptionScanResult(accounts: accounts, hasLockedCredentials: hasLockedCredentials)
    }

    static func resolveSelectedOption(
        selectedAccountID: String?,
        in scanResult: KeyboardSubscriptionScanResult,
    ) -> KeyboardSubscriptionOption {
        guard let selectedAccountID else { return .systemVoice }
        if let matched = scanResult.accounts.first(where: { $0.accountID.caseInsensitiveCompare(selectedAccountID) == .orderedSame }) {
            return .subscription(matched)
        }
        return .systemVoice
    }

    static func loadManagedModelFiles(in directory: URL?) -> [ManagedModelFile] {
        guard let directory,
              let entries = try? FileManager.default.contentsOfDirectory(atPath: directory.path)
        else { return [] }
        let suffix = ".\(SmallFileKind.managedModel.fileExtension)"
        let files: [ManagedModelFile] = entries.sorted().compactMap { name in
            guard name.lowercased().hasSuffix(suffix) else { return nil }
            guard let data = try? Data(contentsOf: directory.appendingPathComponent(name)),
                  case let .usable(file, _) = FilesManagedModelFile(data: data)
            else { return nil }
            return file
        }
        return files.sorted { ($0.creation, $0.objectId) < ($1.creation, $1.objectId) }
    }

    /// Mirrors `SubscriptionModels.hostLabel(for:among:)` so multi-account labels match the main app.
    static func hostLabel(
        for account: ManagedModelFile,
        among accounts: [ManagedModelFile],
        provider: KeyboardSubscriptionProvider,
    ) -> String {
        guard let disambiguator = accountDisambiguator(for: account, among: accounts, provider: provider) else {
            return provider.title
        }
        return "\(provider.title) (\(disambiguator))"
    }

    static func accountSubtitle(
        for account: ManagedModelFile,
        provider: KeyboardSubscriptionProvider,
    ) -> String {
        let email = account.account.email.trimmingCharacters(in: .whitespacesAndNewlines)
        if !email.isEmpty { return email }
        if provider.supportsRegionSelection, let region = account.account.region {
            return localizedRegionLabel(region)
        }
        return provider.title
    }

    private static func accountDisambiguator(
        for account: ManagedModelFile,
        among accounts: [ManagedModelFile],
        provider: KeyboardSubscriptionProvider,
    ) -> String? {
        let sameProvider = accounts.filter { $0.provider == account.provider }
        guard sameProvider.count > 1 else { return nil }

        let email = account.account.email.trimmingCharacters(in: .whitespacesAndNewlines)
        if !email.isEmpty {
            let duplicate = sameProvider.filter {
                $0.account.email.trimmingCharacters(in: .whitespacesAndNewlines) == email
            }.count > 1
            return duplicate ? "\(email) #\(account.objectId.prefix(4))" : email
        }
        if provider.supportsRegionSelection, let region = account.account.region {
            let label = localizedRegionLabel(region)
            let duplicate = sameProvider.filter {
                $0.account.region == account.account.region
                    && $0.account.email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }.count > 1
            return duplicate ? "\(label) #\(account.objectId.prefix(4))" : label
        }
        return String(account.objectId.prefix(6))
    }

    private static func localizedRegionLabel(_ rawRegion: String) -> String {
        if rawRegion.lowercased() == "china" {
            return String(localized: "China Mainland")
        }
        return String(localized: "Global")
    }
}

/// Internal auto-best-model execution plan resolved strictly from the chosen subscription account.
/// Zero model IDs, temperatures, or reasoning controls are exposed in the keyboard UI.
struct KeyboardExecutionPlan: Equatable, Sendable {
    enum WireProtocol: Equatable, Sendable {
        case googleInteractions
        case anthropicMessages
        case openAIResponses
        case openAIChatCompletions
        case traeUtilsChat
    }

    let provider: KeyboardSubscriptionProvider
    let modelIdentifier: String
    let wireProtocol: WireProtocol
    let usesNativeAudio: Bool
    let lowReasoningEffort: Bool
}

enum KeyboardModelRouter {
    static let maxNativeAudioDurationSeconds: TimeInterval = 90
    static let maxNativeAudioBytes: Int = 3_500_000

    static func preferredProcessingMode(
        for provider: KeyboardSubscriptionProvider,
        models: [ManagedModelFile.Model],
    ) -> KeyboardProcessingMode {
        switch provider {
        case .googleAIUltra:
            return .nativeAudio
        case .openRouter:
            return firstOpenRouterAudioModel(in: models) != nil ? .nativeAudio : .textPolish
        default:
            return .textPolish
        }
    }

    static func selectPlan(
        for account: KeyboardSubscriptionAccount,
        audioByteCount: Int,
        audioDurationSeconds: TimeInterval,
        hasKWWKCredentials: Bool = true,
    ) -> KeyboardExecutionPlan {
        let canUseAudio = audioByteCount > KeyboardWAVRecorder.headerByteCount
            && audioByteCount <= maxNativeAudioBytes
            && audioDurationSeconds > 0
            && audioDurationSeconds <= maxNativeAudioDurationSeconds

        let enabledModels = account.models.filter { $0.isEnabled && !$0.identifier.isEmpty }
        let candidateModels = enabledModels.isEmpty ? account.models.filter { !$0.identifier.isEmpty } : enabledModels

        switch account.provider {
        case .googleAIUltra:
            let modelID = pickPreferredModel(
                in: candidateModels,
                exactPriority: ["gemini-3.5-flash-lite", "gemini-4-carbon", "gemini-3.5-flash", "gemini-2.5-flash-lite", "gemini-2.5-flash"],
                substringPriority: ["flash-lite", "carbon", "flash"],
                fallback: "gemini-3.5-flash-lite",
            )
            return KeyboardExecutionPlan(
                provider: .googleAIUltra,
                modelIdentifier: modelID,
                wireProtocol: .googleInteractions,
                usesNativeAudio: canUseAudio,
                lowReasoningEffort: Self.supportsGoogleThinkingLevel(modelID),
            )

        case .openRouter:
            if canUseAudio, let audioModel = firstOpenRouterAudioModel(in: enabledModels) {
                return KeyboardExecutionPlan(
                    provider: .openRouter,
                    modelIdentifier: audioModel.identifier,
                    wireProtocol: .openAIChatCompletions,
                    usesNativeAudio: true,
                    lowReasoningEffort: false,
                )
            }
            let modelID = pickFastTextModel(
                in: candidateModels,
                exactPriority: ["google/gemini-2.5-flash-lite", "google/gemini-2.5-flash", "anthropic/claude-haiku-4.5", "openai/gpt-5-nano", "openai/gpt-4.1-mini"],
                fallback: "google/gemini-2.5-flash-lite",
            )
            return KeyboardExecutionPlan(
                provider: .openRouter,
                modelIdentifier: modelID,
                wireProtocol: .openAIChatCompletions,
                usesNativeAudio: false,
                lowReasoningEffort: false,
            )

        case .claude:
            let modelID = pickPreferredModel(
                in: candidateModels,
                exactPriority: ["claude-haiku-4-5", "claude-haiku-4-5-20251001", "claude-3-5-haiku-latest"],
                substringPriority: ["haiku"],
                fallback: "claude-haiku-4-5",
            )
            return KeyboardExecutionPlan(
                provider: .claude,
                modelIdentifier: modelID,
                wireProtocol: .anthropicMessages,
                usesNativeAudio: false,
                lowReasoningEffort: false,
            )

        case .chatGPT:
            let modelID = pickPreferredModel(
                in: candidateModels,
                exactPriority: ["gpt-5.4-nano", "gpt-5.4-mini", "gpt-5-nano", "gpt-5-mini", "gpt-4.1-nano", "gpt-4.1-mini", "gpt-4o-mini"],
                substringPriority: ["nano", "mini"],
                fallback: candidateModels.first?.identifier ?? "gpt-5-mini",
            )
            return KeyboardExecutionPlan(
                provider: .chatGPT,
                modelIdentifier: modelID,
                wireProtocol: .openAIResponses,
                usesNativeAudio: false,
                lowReasoningEffort: Self.isOpenAIReasoningModel(modelID),
            )

        case .kimiCode:
            let modelID = pickPreferredModel(
                in: candidateModels,
                exactPriority: ["k3.2-flash", "kimi-for-coding-highspeed", "kimi-for-coding"],
                substringPriority: ["flash", "highspeed"],
                fallback: "k3.2-flash",
            )
            return KeyboardExecutionPlan(
                provider: .kimiCode,
                modelIdentifier: modelID,
                wireProtocol: hasKWWKCredentials ? .anthropicMessages : .openAIResponses,
                usesNativeAudio: false,
                lowReasoningEffort: hasKWWKCredentials,
            )

        case .githubCopilot:
            let modelID = pickFastTextModel(
                in: candidateModels,
                exactPriority: ["gpt-4.1", "gpt-4o-mini", "gemini-4-carbon", "claude-haiku-4.5", "claude-haiku-5.5", "gemini-2.5-flash", "gpt-5-mini"],
                fallback: candidateModels.first?.identifier ?? "gpt-4o-mini",
            )
            let wire: KeyboardExecutionPlan.WireProtocol = if modelID.lowercased().hasPrefix("claude") {
                .anthropicMessages
            } else if Self.isOpenAIReasoningModel(modelID) {
                .openAIResponses
            } else {
                .openAIChatCompletions
            }
            return KeyboardExecutionPlan(
                provider: .githubCopilot,
                modelIdentifier: modelID,
                wireProtocol: wire,
                usesNativeAudio: false,
                lowReasoningEffort: wire == .openAIResponses,
            )

        case .xai:
            let modelID = pickFastTextModel(
                in: candidateModels,
                exactPriority: ["grok-4-fast-non-reasoning", "grok-3-mini-fast", "grok-3-mini", "grok-4-fast"],
                fallback: candidateModels.first?.identifier ?? "grok-3-mini",
            )
            return KeyboardExecutionPlan(
                provider: .xai,
                modelIdentifier: modelID,
                wireProtocol: .openAIChatCompletions,
                usesNativeAudio: false,
                lowReasoningEffort: false,
            )

        case .openCodeGo:
            let picked = pickFastTextModelRecord(in: candidateModels)
            let modelID = picked?.identifier ?? "glm-5.3"
            let wire: KeyboardExecutionPlan.WireProtocol = picked?.wireFormat == "responses"
                ? .openAIResponses
                : .openAIChatCompletions
            return KeyboardExecutionPlan(
                provider: .openCodeGo,
                modelIdentifier: modelID,
                wireProtocol: wire,
                usesNativeAudio: false,
                lowReasoningEffort: false,
            )

        case .openCodeZen:
            let modelID = pickFastTextModel(
                in: candidateModels,
                exactPriority: ["claude-haiku-4-5", "gemini-2.5-flash", "gpt-5-mini"],
                fallback: candidateModels.first?.identifier ?? "claude-sonnet-5",
            )
            let wire: KeyboardExecutionPlan.WireProtocol = modelID.lowercased().hasPrefix("claude")
                ? .anthropicMessages
                : .openAIChatCompletions
            return KeyboardExecutionPlan(
                provider: .openCodeZen,
                modelIdentifier: modelID,
                wireProtocol: wire,
                usesNativeAudio: false,
                lowReasoningEffort: false,
            )

        case .zai:
            let modelID = pickFastTextModel(
                in: candidateModels,
                exactPriority: ["glm-4.5-air", "glm-4.5-flash", "glm-4-flash", "glm-5.3"],
                fallback: candidateModels.first?.identifier ?? "glm-5.3",
            )
            return KeyboardExecutionPlan(
                provider: .zai,
                modelIdentifier: modelID,
                wireProtocol: .openAIChatCompletions,
                usesNativeAudio: false,
                lowReasoningEffort: false,
            )

        case .trae:
            let modelID = pickFastTextModel(
                in: candidateModels,
                exactPriority: ["auto", "Doubao-Seed-2.1-Turbo", "DeepSeek-V4-Flash-Official", "Doubao-Seed-Evolving"],
                fallback: candidateModels.first?.identifier ?? "auto",
            )
            return KeyboardExecutionPlan(
                provider: .trae,
                modelIdentifier: modelID,
                wireProtocol: .traeUtilsChat,
                usesNativeAudio: false,
                lowReasoningEffort: false,
            )

        case .workBuddy, .raccoon:
            let modelID = pickFastTextModel(
                in: candidateModels,
                exactPriority: [],
                fallback: candidateModels.first?.identifier ?? "auto",
            )
            return KeyboardExecutionPlan(
                provider: account.provider,
                modelIdentifier: modelID,
                wireProtocol: .openAIChatCompletions,
                usesNativeAudio: false,
                lowReasoningEffort: false,
            )

        case .fireworksNexus:
            let modelID = pickFastTextModel(
                in: candidateModels,
                exactPriority: ["auto"],
                fallback: candidateModels.first?.identifier ?? "auto",
            )
            let wire: KeyboardExecutionPlan.WireProtocol = modelID == "auto"
                ? .anthropicMessages
                : .openAIChatCompletions
            return KeyboardExecutionPlan(
                provider: .fireworksNexus,
                modelIdentifier: modelID,
                wireProtocol: wire,
                usesNativeAudio: false,
                lowReasoningEffort: false,
            )
        }
    }

    static func firstOpenRouterAudioModel(in models: [ManagedModelFile.Model]) -> ManagedModelFile.Model? {
        let enabled = models.filter { $0.isEnabled && !$0.identifier.isEmpty }
        if let explicit = enabled.first(where: { $0.capabilities.contains(.auditory) }) {
            return explicit
        }
        let knownAudioSubstrings = [
            "gemini-3.5-flash",
            "gemini-2.5-flash",
            "gemini-2.0-flash",
            "voxtral",
            "gpt-audio",
        ]
        for token in knownAudioSubstrings {
            if let match = enabled.first(where: { $0.identifier.lowercased().contains(token) }) {
                return match
            }
        }
        return nil
    }

    private static func pickPreferredModel(
        in models: [ManagedModelFile.Model],
        exactPriority: [String],
        substringPriority: [String],
        fallback: String,
    ) -> String {
        for exact in exactPriority {
            if let match = models.first(where: { $0.identifier.caseInsensitiveCompare(exact) == .orderedSame }) {
                return match.identifier
            }
        }
        for sub in substringPriority {
            if let match = models.first(where: {
                let lower = $0.identifier.lowercased()
                return lower.contains(sub) && !isHeavyReasoningName(lower)
            }) {
                return match.identifier
            }
        }
        return models.first?.identifier ?? fallback
    }

    private static func pickFastTextModel(
        in models: [ManagedModelFile.Model],
        exactPriority: [String],
        fallback: String,
    ) -> String {
        for exact in exactPriority {
            if let match = models.first(where: { $0.identifier.caseInsensitiveCompare(exact) == .orderedSame }) {
                return match.identifier
            }
        }
        return pickFastTextModelRecord(in: models)?.identifier ?? fallback
    }

    private static func pickFastTextModelRecord(in models: [ManagedModelFile.Model]) -> ManagedModelFile.Model? {
        let fastTokens = ["flash-lite", "nano", "haiku", "flash", "mini", "air", "lite", "fast", "instant", "highspeed", "small"]
        let nonMandatory = models.filter { $0.mandatoryReasoning != true }
        let pool = nonMandatory.isEmpty ? models : nonMandatory
        for token in fastTokens {
            if let match = pool.first(where: {
                let lower = $0.identifier.lowercased()
                return lower.contains(token) && !isHeavyReasoningName(lower)
            }) {
                return match
            }
        }
        if let light = pool.first(where: { !isHeavyReasoningName($0.identifier.lowercased()) }) {
            return light
        }
        return pool.first ?? models.first
    }

    static func isOpenAIReasoningModel(_ modelID: String) -> Bool {
        let lower = modelID.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let slug = lower.split(separator: "/").last.map(String.init) ?? lower
        if slug.hasPrefix("gpt-5") || slug.hasPrefix("gpt-6") || slug.hasPrefix("codex") {
            return true
        }
        for prefix in ["o1", "o3", "o4"] {
            if slug == prefix
                || slug.hasPrefix("\(prefix)-")
                || slug.hasPrefix("\(prefix).")
                || slug.hasPrefix("\(prefix)_")
            {
                return true
            }
        }
        return false
    }

    static func supportsGoogleThinkingLevel(_ modelID: String) -> Bool {
        let lower = modelID.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let slug = lower.split(separator: "/").last.map(String.init) ?? lower
        if slug.hasPrefix("gemini-2") || slug.hasPrefix("gemini-1") {
            return false
        }
        return slug.hasPrefix("gemini-3")
            || slug.hasPrefix("gemini-4")
            || slug.hasPrefix("gemini-5")
            || slug.hasPrefix("gemini-helium")
            || slug.hasPrefix("gemma-4")
    }

    static func googleThinkingLevel(for modelID: String) -> String? {
        guard supportsGoogleThinkingLevel(modelID) else { return nil }
        let lower = modelID.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let slug = lower.split(separator: "/").last.map(String.init) ?? lower
        if slug.contains("hydrogen") || slug.contains("neon") || slug.hasSuffix("-pro") {
            return "low"
        }
        return "minimal"
    }

    private static func isHeavyReasoningName(_ lower: String) -> Bool {
        let heavyTokens = ["opus", "reasoner", "thinking", "-r1", "/r1", "o1-", "o3-", "deep-research"]
        return heavyTokens.contains { lower.contains($0) }
    }
}
