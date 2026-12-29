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

    /// Has an API that turns a recording into text with the same sign-in.
    var canTranscribe: Bool {
        switch self {
        case .chatGPT, .googleAIUltra, .openRouter, .openCodeZen:
            true
        case .claude, .kimiCode, .githubCopilot, .xai, .openCodeGo, .zai, .workBuddy, .trae, .raccoon, .fireworksNexus:
            false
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

struct KeyboardSubscriptionAccount: Equatable, Identifiable, Sendable {
    let accountID: String
    let provider: KeyboardSubscriptionProvider
    let displayName: String
    let accountLabel: String
    let region: String?
    let models: [ManagedModelFile.Model]
    /// Good for text, not for recordings: `SubscriptionCredential.isFormerChatGPTSignIn`.
    var isFormerChatGPTSignIn = false

    var id: String { accountID }

    /// Whether this account can currently transcribe audio recordings.
    var canTranscribe: Bool {
        provider.canTranscribe && !(provider == .chatGPT && isFormerChatGPTSignIn)
    }

    /// Secondary label shown in pickers when `displayName` has not already been disambiguated and `accountLabel` adds info.
    var menuSubtitle: String? {
        guard displayName == provider.title else { return nil }
        let trimmed = accountLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != displayName else { return nil }
        return trimmed
    }
}

struct KeyboardSubscriptionScanResult: Equatable, Sendable {
    let accounts: [KeyboardSubscriptionAccount]
    let hasLockedCredentials: Bool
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
        var formerSignIns: Set<String> = []

        for file in allFiles {
            guard let provider = KeyboardSubscriptionProvider(rawValue: file.provider) else { continue }
            do {
                guard let credential = try credentialStore.credential(for: file.objectId),
                      credential.tokens != nil
                else { continue }
                eligible.append((file, provider))
                if credential.isFormerChatGPTSignIn { formerSignIns.insert(file.objectId) }
            } catch KeyboardCredentialError.deviceLocked {
                hasLockedCredentials = true
            } catch {
                continue
            }
        }

        return KeyboardSubscriptionScanResult(
            accounts: accounts(for: eligible) { formerSignIns.contains($0) },
            hasLockedCredentials: hasLockedCredentials,
        )
    }

    static func accounts(
        for signedIn: [(file: ManagedModelFile, provider: KeyboardSubscriptionProvider)],
        isFormerChatGPTSignIn: (String) -> Bool = { _ in false },
    ) -> [KeyboardSubscriptionAccount] {
        let files = signedIn.map(\.file)
        return signedIn.map { item in
            KeyboardSubscriptionAccount(
                accountID: item.file.objectId,
                provider: item.provider,
                displayName: hostLabel(for: item.file, among: files, provider: item.provider),
                accountLabel: accountSubtitle(for: item.file, provider: item.provider),
                region: item.file.account.region,
                models: item.file.models,
                isFormerChatGPTSignIn: isFormerChatGPTSignIn(item.file.objectId),
            )
        }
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

    /// The cloud models the person set up, with their keys.
    static func cloudModels(in directory: URL? = AppGroup.sharedCloudModelsURL) -> [CloudModelFile] {
        guard let directory, let entries = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return [] }
        return entries.compactMap { try? CloudModelFile.decode(from: Data(contentsOf: directory.appendingPathComponent($0))) }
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

/// How a service wants its requests written.
enum KeyboardWireProtocol: Equatable, Sendable {
    case googleInteractions
    case anthropicMessages
    case openAIResponses
    case openAIChatCompletions
    case traeUtilsChat
}

enum KeyboardModelRouter {
    /// Goes by the model: GitHub Copilot and OpenCode have a format for each maker. The gateway of OpenCode Zen takes
    /// the makers that are not named here as Chat Completions.
    static func wireProtocol(
        for model: ManagedModelFile.Model,
        of provider: KeyboardSubscriptionProvider,
        hasKWWKCredentials: Bool = true,
    ) -> KeyboardWireProtocol {
        let name = model.identifier.lowercased()
        switch provider {
        case .googleAIUltra: return .googleInteractions
        case .claude: return .anthropicMessages
        case .chatGPT: return .openAIResponses
        case .kimiCode: return hasKWWKCredentials ? .anthropicMessages : .openAIResponses
        case .githubCopilot, .openCodeZen:
            if name.hasPrefix("claude") { return .anthropicMessages }
            let usesResponses = isOpenAIReasoningModel(name) || ["grok-", "mai-", "muse-", "subq-"].contains(where: name.hasPrefix)
            return usesResponses ? .openAIResponses : .openAIChatCompletions
        case .openCodeGo: return model.wireFormat == "responses" ? .openAIResponses : .openAIChatCompletions
        case .trae: return .traeUtilsChat
        case .fireworksNexus: return name == "auto" ? .anthropicMessages : .openAIChatCompletions
        case .openRouter, .xai, .zai, .workBuddy, .raccoon: return .openAIChatCompletions
        }
    }

    /// The least effort the model takes. Nil for a model that cannot be told.
    static func openAIReasoningEffort(for modelID: String) -> String? {
        guard isOpenAIReasoningModel(modelID) else { return nil }
        return modelID.lowercased().contains("-pro") ? "medium" : "low"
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

    static let googleTranscriptionFallbackModel = "gemini-3.5-flash-lite"

    /// Picks a fast audio-capable Gemini model for Google AI Ultra transcription.
    static func googleTranscriptionModel(for account: KeyboardSubscriptionAccount) -> String {
        let enabled = account.models.filter { $0.isEnabled && !$0.identifier.isEmpty }
        let candidates = enabled.isEmpty ? account.models.filter { !$0.identifier.isEmpty } : enabled
        let exactPriority = [
            "gemini-3.5-flash-lite",
            "gemini-4-carbon",
            "gemini-4-hydrogen",
            "gemini-4-neon",
            "gemini-helium",
        ]
        for exact in exactPriority {
            if let match = candidates.first(where: { $0.identifier.caseInsensitiveCompare(exact) == .orderedSame }) {
                return match.identifier
            }
        }
        for token in ["flash-lite", "carbon", "flash", "hydrogen", "neon", "helium"] {
            if let match = candidates.first(where: {
                let lower = $0.identifier.lowercased()
                return lower.contains(token) && !lower.contains("deep-research")
            }) {
                return match.identifier
            }
        }
        if let gemini = candidates.first(where: {
            let lower = $0.identifier.lowercased()
            return lower.hasPrefix("gemini") && !lower.contains("deep-research")
        }) {
            return gemini.identifier
        }
        return googleTranscriptionFallbackModel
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
        if slug.contains("carbon") || slug.contains("hydrogen") || slug.contains("neon") || slug.hasSuffix("-pro") {
            return "low"
        }
        return "minimal"
    }
}
