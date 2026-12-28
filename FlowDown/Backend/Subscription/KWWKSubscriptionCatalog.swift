import Foundation
import KWWKAI
import Storage
import UIKit

/// Region selector shared by multi-region subscription providers (Kimi Code, Qoder, WorkBuddy, Trae, Z.AI / BigModel).
enum SubscriptionRegion: String, CaseIterable, Sendable {
    case global
    case china

    var apiBaseURL: URL {
        switch self {
        case .global: URL(string: "https://api.kimi.ai/coding/v1")!
        case .china: URL(string: "https://api.kimi.com/coding/v1")!
        }
    }

    var responsesURL: URL { apiBaseURL.appending(path: "responses") }
    var modelsURL: URL { apiBaseURL.appending(path: "models") }

    var consoleURL: URL {
        switch self {
        case .global: URL(string: "https://www.kimi.ai/code/console")!
        case .china: URL(string: "https://www.kimi.com/code/console")!
        }
    }

    var localizedTitle: String {
        switch self {
        case .global: String(localized: "Global")
        case .china: String(localized: "China Mainland")
        }
    }

    var hostLabel: String {
        switch self {
        case .global: "kimi.ai"
        case .china: "kimi.com"
        }
    }

    var consoleHostDisplay: String {
        switch self {
        case .global: "kimi.ai/code/console"
        case .china: "kimi.com/code/console"
        }
    }

    static var defaultRegion: SubscriptionRegion { defaultRegion(for: .current) }

    static func defaultRegion(for locale: Locale) -> SubscriptionRegion {
        locale.region?.identifier.uppercased() == "CN" ? .china : .global
    }
}

/// Backward-compatible alias for `KimiCodeSubscriptionClient` and existing tests.
typealias KimiCodeRegion = SubscriptionRegion

/// Bridges `kwwk`'s bundled catalogs, live account model listings, account profiles, and token-plan verification
/// into FlowDown's `ManagedModelFile` and `KWWKAI.Model` types.
enum KWWKSubscriptionCatalog {
    /// Device fingerprint passed to `KimiCodingOAuthProvider` and `OAuthLogin.loginKimiCoding`, backed by FlowDown's
    /// Keychain host ID instead of `~/.kwwk/kimi-device-id` (sandbox-safe on iOS and Mac Catalyst).
    static func kimiDeviceIdentity(hostID: String) -> KimiDeviceIdentity {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        #if targetEnvironment(macCatalyst)
            let osVersion = "macOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
            let deviceModel = "Mac"
        #else
            let osVersion = "iOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
            let deviceModel = "iOS"
        #endif
        return KimiDeviceIdentity(
            deviceId: hostID,
            deviceName: "FlowDown",
            deviceModel: deviceModel,
            osVersion: osVersion,
        )
    }

    /// Maps a FlowDown `(SubscriptionProvider, SubscriptionRegion?)` pair to its exact `kwwk` store ID.
    static func storeID(for provider: SubscriptionProvider, region: SubscriptionRegion?) -> String? {
        let resolvedRegion = region ?? .defaultRegion
        switch provider {
        case .openRouter, .openCodeGo:
            return nil
        case .chatGPT:
            return "openai-codex"
        case .claude:
            return "anthropic"
        case .githubCopilot:
            return "github-copilot"
        case .cursor:
            return "cursor"
        case .devin:
            return "devin"
        case .kiro:
            return "kiro"
        case .qoder:
            return resolvedRegion == .china ? QoderSite.cn.id : QoderSite.global.id
        case .workBuddy:
            return resolvedRegion == .china ? WorkBuddySite.china.id : WorkBuddySite.international.id
        case .trae:
            return resolvedRegion == .china ? TraeSite.china.id : TraeSite.international.id
        case .raccoon:
            return RaccoonOAuth.providerId
        case .kimiCode:
            return resolvedRegion == .china ? KimiSite.china.id : KimiSite.global.id
        case .xai:
            return "xai"
        case .googleAIUltra:
            return GoogleAiUltraOAuth.providerId
        case .zai:
            return resolvedRegion == .china ? ZaiSite.china.id : ZaiSite.global.id
        case .openCodeZen:
            return OpenCodePlan.zen.id
        case .fireworksNexus:
            return FireworksNexus.providerId
        }
    }

    /// Resolves the `KWWKAI.Model` with full wire metadata (`api`, `compat`, `thinkingLevelMap`, `baseURL`, `headers`)
    /// for a kwwk-backed subscription model, stamped with FlowDown's private registry `providerScope`.
    static func kwwkModel(
        identifier: String,
        provider: SubscriptionProvider,
        region: SubscriptionRegion?,
        providerScope: String,
        credentials: OAuthCredentials? = nil,
    ) -> KWWKAI.Model {
        let storeID = storeID(for: provider, region: region) ?? provider.rawValue
        var model: KWWKAI.Model
        switch provider {
        case .chatGPT:
            // As `StoredProviders.registerCodex` has it.
            let catalog = ModelsCatalog.model(provider: storeID, id: identifier)
            var compat = ModelCompat()
            compat.serviceTiers = catalog?.compat?.serviceTiers
            // kwwk goes by the provider's name for this one, which is FlowDown's scope here.
            compat.maxImagesPerRequest = 200
            model = KWWKAI.Model(
                id: identifier,
                name: catalog?.name ?? identifier,
                api: "chatgpt-codex",
                provider: providerScope,
                baseURL: "https://chatgpt.com",
                reasoning: catalog?.reasoning ?? true,
                input: catalog?.input ?? [.text, .image],
                contextWindow: catalog?.contextWindow ?? 272_000,
                // The endpoint refuses a limit.
                maxTokens: 0,
                compat: compat,
                thinkingLevelMap: catalog?.thinkingLevelMap,
                promptCache: catalog?.promptCache,
            )
        case .claude:
            let catalog = ModelsCatalog.model(provider: "anthropic", id: identifier)
            let catalogMaxTokens = catalog?.maxTokens ?? 128_000
            let routeMaxTokens = AnthropicProvider.claudeCodeMaximumOutputTokens
            let maxTokens = catalogMaxTokens > 0 ? min(catalogMaxTokens, routeMaxTokens) : routeMaxTokens
            model = KWWKAI.Model(
                id: identifier,
                name: catalog?.name ?? identifier,
                api: "anthropic-messages",
                provider: providerScope,
                baseURL: "https://api.anthropic.com",
                reasoning: catalog?.reasoning ?? true,
                input: catalog?.input ?? [.text, .image],
                contextWindow: min(catalog?.contextWindow ?? 200_000, 200_000),
                maxTokens: maxTokens,
                compat: catalog?.compat,
                thinkingLevelMap: catalog?.thinkingLevelMap,
                promptCache: catalog?.promptCache,
            )
        case .githubCopilot:
            let baseURL = copilotBaseURL(from: credentials)
            if var catalog = ModelsCatalog.model(provider: "github-copilot", id: identifier) {
                catalog.provider = providerScope
                catalog.baseURL = baseURL
                model = catalog
            } else {
                model = KWWKAI.Model(
                    id: identifier,
                    name: identifier,
                    api: "openai-completions",
                    provider: providerScope,
                    baseURL: baseURL,
                    reasoning: false,
                    input: [.text, .image],
                    contextWindow: 200_000,
                    maxTokens: 128_000,
                )
            }
        case .cursor:
            let catalog = ModelsCatalog.model(provider: "cursor", id: identifier)
            model = KWWKAI.Model(
                id: identifier,
                name: catalog?.name ?? identifier,
                api: "cursor-agent",
                provider: providerScope,
                baseURL: "https://api2.cursor.sh",
                reasoning: catalog?.reasoning ?? true,
                input: catalog?.input ?? [.text],
                contextWindow: catalog?.contextWindow ?? 200_000,
                maxTokens: catalog?.maxTokens ?? 64_000,
                compat: catalog?.compat,
                thinkingLevelMap: catalog?.thinkingLevelMap,
            )
        case .devin:
            model = devinModel(id: identifier)
            model.provider = providerScope
        case .kiro:
            model = kiroModel(id: identifier)
            model.provider = providerScope
            if let credentials, let apiRegion = KiroOAuth.apiRegion(credentials) {
                model.baseURL = KiroModels.runtimeURL(region: apiRegion)
            }
        case .qoder:
            let site = QoderSite.of(storeID)
            model = qoderModel(id: identifier, site: site)
            model.provider = providerScope
        case .workBuddy:
            let site = WorkBuddySite.site(id: storeID) ?? .international
            model = WorkBuddyModels.model(site: site, id: identifier)
            model.provider = providerScope
        case .trae:
            let site = TraeSite.site(id: storeID) ?? .international
            model = TraeModels.model(site: site, id: identifier)
            model.provider = providerScope
        case .raccoon:
            model = RaccoonModels.model(id: identifier)
            model.provider = providerScope
        case .kimiCode:
            let site = KimiSite.site(id: storeID) ?? .global
            let catalog = ModelsCatalog.model(provider: site.id, id: identifier)
            var fallbackCompat = ModelCompat()
            fallbackCompat.allowEmptySignature = true
            fallbackCompat.forceAdaptiveThinking = true
            model = KWWKAI.Model(
                id: identifier,
                name: catalog?.name ?? identifier,
                api: "anthropic-messages",
                provider: providerScope,
                baseURL: catalog?.baseURL ?? site.apiBaseURL,
                reasoning: catalog?.reasoning ?? true,
                input: catalog?.input ?? [.text, .image],
                cost: catalog?.cost ?? ModelCost(),
                contextWindow: catalog?.contextWindow ?? 262_144,
                maxTokens: catalog?.maxTokens ?? 32_768,
                headers: catalog?.headers ?? ["User-Agent": "KimiCLI/1.5"],
                compat: catalog?.compat ?? fallbackCompat,
                thinkingLevelMap: catalog?.thinkingLevelMap,
            )
        case .xai:
            let catalog = ModelsCatalog.model(provider: "xai", id: identifier)
            var fallbackCompat = ModelCompat()
            fallbackCompat.supportsDeveloperRole = false
            fallbackCompat.supportsReasoningEffort = false
            fallbackCompat.supportsStore = false
            model = KWWKAI.Model(
                id: identifier,
                name: catalog?.name ?? identifier,
                api: "openai-completions",
                provider: providerScope,
                baseURL: catalog?.baseURL ?? "https://api.x.ai/v1",
                reasoning: catalog?.reasoning ?? true,
                input: catalog?.input ?? [.text, .image],
                cost: catalog?.cost ?? ModelCost(),
                contextWindow: catalog?.contextWindow ?? 1_000_000,
                maxTokens: catalog?.maxTokens ?? 30_000,
                headers: catalog?.headers,
                compat: catalog?.compat ?? fallbackCompat,
                thinkingLevelMap: catalog?.thinkingLevelMap,
            )
        case .googleAIUltra:
            let catalog = ModelsCatalog.model(provider: GoogleAiUltraOAuth.providerId, id: identifier)
            model = KWWKAI.Model(
                id: identifier,
                name: catalog?.name ?? identifier,
                api: GoogleInteractionsProvider.apiName,
                provider: providerScope,
                baseURL: catalog?.baseURL ?? GoogleInteractionsProvider.defaultBaseURL,
                reasoning: catalog?.reasoning ?? true,
                input: catalog?.input ?? [.text, .image],
                cost: catalog?.cost ?? ModelCost(),
                contextWindow: catalog?.contextWindow ?? 1_048_576,
                maxTokens: catalog?.maxTokens ?? 65_536,
                headers: catalog?.headers,
                compat: catalog?.compat,
                thinkingLevelMap: catalog?.thinkingLevelMap,
            )
        case .zai:
            let fallbackBase = storeID == ZaiSite.china.id
                ? "https://open.bigmodel.cn/api/coding/paas/v4"
                : "https://api.z.ai/api/coding/paas/v4"
            let catalog = ModelsCatalog.model(provider: storeID, id: identifier)
            var fallbackCompat = ModelCompat()
            fallbackCompat.thinkingFormat = "zai"
            fallbackCompat.zaiToolStream = true
            model = KWWKAI.Model(
                id: identifier,
                name: catalog?.name ?? identifier,
                api: "openai-completions",
                provider: providerScope,
                baseURL: catalog?.baseURL ?? fallbackBase,
                reasoning: catalog?.reasoning ?? true,
                input: catalog?.input ?? [.text],
                cost: catalog?.cost ?? ModelCost(),
                contextWindow: catalog?.contextWindow ?? 204_800,
                maxTokens: catalog?.maxTokens ?? 131_072,
                headers: catalog?.headers,
                compat: catalog?.compat ?? fallbackCompat,
                thinkingLevelMap: catalog?.thinkingLevelMap,
                promptCache: catalog?.promptCache,
            )
        case .openCodeZen:
            let catalog = ModelsCatalog.model(provider: OpenCodePlan.zen.id, id: identifier)
            let api = catalog.map(\.api).flatMap { OpenCodePlan.wires.contains($0) ? $0 : nil } ?? "openai-completions"
            var fallbackCompat = ModelCompat()
            fallbackCompat.maxTokensField = "max_tokens"
            fallbackCompat.supportsDeveloperRole = false
            fallbackCompat.supportsStore = false
            fallbackCompat.supportsStrictMode = true
            model = KWWKAI.Model(
                id: identifier,
                name: catalog?.name ?? identifier,
                api: api,
                provider: providerScope,
                baseURL: OpenCodePlan.zen.rootURL,
                reasoning: catalog?.reasoning ?? false,
                input: catalog?.input ?? [.text],
                cost: catalog?.cost ?? ModelCost(),
                contextWindow: catalog?.contextWindow ?? 131_072,
                maxTokens: catalog?.maxTokens ?? 32_000,
                headers: catalog?.headers,
                compat: catalog?.compat ?? fallbackCompat,
                thinkingLevelMap: catalog?.thinkingLevelMap,
            )
        case .fireworksNexus:
            model = FireworksNexus.model(id: identifier)
            model.provider = providerScope
        case .chatGPT, .openRouter, .openCodeGo:
            model = KWWKAI.Model(
                id: identifier,
                name: identifier,
                api: SubscriptionHTTPDefaults.completionsAPI,
                provider: providerScope,
            )
        }
        // Subscription routes never take audio input in FlowDown.
        model.input = model.input.filter { $0 != .audio }
        if model.input.isEmpty { model.input = [.text] }
        return model
    }

    static func copilotBaseURL(from credentials: OAuthCredentials?) -> String {
        if case let .string(endpoint)? = credentials?.extras["endpoint"], !endpoint.isEmpty {
            return endpoint
        }
        return "https://api.individual.githubcopilot.com"
    }

    /// Which of the person's ChatGPT workspaces the requests are for.
    static func chatGPTAccountID(from credentials: OAuthCredentials) -> String? {
        extraString(credentials, keys: ["accountId"]) ?? OpenAICodexOAuthProvider.extractAccountId(fromJWT: credentials.access)
    }

    // MARK: Model Catalogs & Live Fetch

    static func bundledModels(for provider: SubscriptionProvider, storeID: String) -> [KWWKAI.Model] {
        let models = ModelsCatalog.models(for: storeID)
        return ordered(models, for: provider, storeID: storeID)
    }

    /// Initial models written to `.fdmm` on sign-in for on-demand catalog providers (pre-enables the provider's
    /// default/auto model so the user can chat immediately while browsing the full catalog in Choose Models).
    static func initialEnabledModels(for provider: SubscriptionProvider, storeID: String, catalog: [ManagedModelFile.Model]) -> [ManagedModelFile.Model] {
        guard provider.usesOnDemandCatalog else { return catalog }
        if provider == .openRouter { return [] }
        let preferredIDs: [String] = switch provider {
        case .cursor: ["default"]
        case .devin: [DevinModels.defaultModelId]
        case .openCodeZen: [OpenCodePlan.zen.defaultModel]
        case .fireworksNexus: [FireworksNexus.defaultModelId]
        default: []
        }
        var picked: [ManagedModelFile.Model] = []
        for id in preferredIDs {
            if var match = catalog.first(where: { $0.identifier.lowercased() == id.lowercased() }) {
                match.isEnabled = true
                picked.append(match)
            }
        }
        if picked.isEmpty, var first = catalog.first {
            first.isEnabled = true
            picked.append(first)
        }
        return picked
    }

    /// Fetches the live model list for `provider` when supported, falling back cleanly to kwwk's bundled catalog.
    static func fetchModels(
        for provider: SubscriptionProvider,
        storeID: String,
        credentials: OAuthCredentials,
        client: any HTTPClient,
    ) async throws -> [ManagedModelFile.Model] {
        let fetched: [KWWKAI.Model]
        switch provider {
        case .cursor:
            let live = try? await CursorModelCatalog.fetchUsableModels(apiKey: credentials.access, client: client)
            fetched = (live?.isEmpty == false ? live! : bundledModels(for: provider, storeID: storeID))
        case .devin:
            let baseURL: String = if case let .string(endpoint)? = credentials.extras["apiEndpoint"], !endpoint.isEmpty {
                endpoint
            } else {
                DevinOAuth.apiEndpoint
            }
            let live = try? await DevinModels.fetch(apiKey: credentials.access, baseURL: baseURL, client: client)
            fetched = (live?.isEmpty == false ? live! : bundledModels(for: provider, storeID: storeID))
        case .kiro:
            let live = try? await KiroModels.fetch(credentials: credentials, client: client)
            fetched = (live?.isEmpty == false ? live! : bundledModels(for: provider, storeID: storeID))
        case .qoder:
            let site = QoderSite.of(storeID)
            let live = try? await QoderModels.fetch(site: site, credentials: credentials, client: client)
            fetched = (live?.isEmpty == false ? live! : bundledModels(for: provider, storeID: storeID))
        case .workBuddy:
            let site = WorkBuddySite.site(id: storeID) ?? .international
            let live = try? await WorkBuddyModels.fetch(site: site, credentials: credentials, client: client).map(\.model)
            fetched = (live?.isEmpty == false ? live! : bundledModels(for: provider, storeID: storeID))
        case .trae:
            let site = TraeSite.site(id: storeID) ?? .international
            let live = try? await TraeModels.fetch(site: site, credentials: credentials, client: client)
            fetched = (live?.isEmpty == false ? live! : bundledModels(for: provider, storeID: storeID))
        case .raccoon:
            let live = try? await RaccoonModels.fetch(credentials: credentials, client: client)
            fetched = (live?.isEmpty == false ? live! : bundledModels(for: provider, storeID: storeID))
        case .chatGPT, .claude, .githubCopilot, .kimiCode, .xai, .googleAIUltra, .zai, .openCodeZen, .fireworksNexus:
            fetched = bundledModels(for: provider, storeID: storeID)
        case .openRouter, .openCodeGo:
            fetched = []
        }

        let orderedModels = ordered(fetched, for: provider, storeID: storeID)
        let enableAllByDefault = !provider.usesOnDemandCatalog && orderedModels.count <= 16
        return orderedModels.enumerated().map { index, model in
            let isOn = provider.usesOnDemandCatalog ? false : (enableAllByDefault || index < 8)
            var converted = convert(model, isEnabled: isOn)
            if provider == .chatGPT { converted.capabilities.insert(.developerRole) }
            return converted
        }
    }

    static func convert(_ model: KWWKAI.Model, isEnabled: Bool) -> ManagedModelFile.Model {
        var capabilities: Set<ModelCapabilities> = [.tool]
        if model.input.contains(.image) {
            capabilities.insert(.visual)
        }
        let displayName = model.name.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? model.id
        return ManagedModelFile.Model(
            identifier: model.id,
            name: displayName,
            capabilities: capabilities,
            contextLength: model.contextWindow > 0 ? model.contextWindow : nil,
            isEnabled: isEnabled,
            wireFormat: nil,
            mandatoryReasoning: nil,
        )
    }

    /// Best-effort post-login Copilot model policy enablement (enables Claude/Gemini/Grok models on the account).
    static func enableCopilotModelsIfNeeded(credentials: OAuthCredentials, client: any HTTPClient) async {
        let ids = ModelsCatalog.models(for: "github-copilot").map(\.id)
        guard !ids.isEmpty else { return }
        let baseURL = URL(string: copilotBaseURL(from: credentials)) ?? URL(string: "https://api.individual.githubcopilot.com")!
        await OAuthLogin.enableCopilotModels(
            sessionToken: credentials.access,
            baseURL: baseURL,
            modelIds: ids,
            callbacks: OAuthLogin.Callbacks(),
            client: client,
        )
    }

    // MARK: Account Identity

    /// Extracts a stable non-secret `ManagedModelFile.Account` from `kwwk` OAuth credentials (live profile + offline fallback).
    static func accountIdentity(
        provider: SubscriptionProvider,
        storeID: String,
        region: SubscriptionRegion?,
        credentials: OAuthCredentials,
        client: any HTTPClient,
    ) async -> ManagedModelFile.Account {
        let fetchedProfile = try? await OAuthAccountProfiles.fetchProfile(
            providerId: storeID,
            credentials: credentials,
            using: client,
        )
        let profile = fetchedProfile ?? OAuthAccountProfiles.localProfile(providerId: storeID, credentials: credentials)
        // The address is what tells ChatGPT accounts apart: another name must not stand in for it.
        let label = provider == .chatGPT
            ? profile?.email ?? ""
            : profile?.preferredLabel ?? profile?.organization ?? ""
        let rawSubject = profile?.dedupIdentity
            ?? profile?.identity
            ?? extraString(credentials, keys: ["uid", "userId", "user_id", "officeIdentity", "accountId"])
            ?? SubscriptionIdentity.sha256Hex("\(storeID):\(credentials.refresh.isEmpty ? credentials.access : credentials.refresh)")
        let subject = provider.supportsRegionSelection ? "\(storeID):\(rawSubject)" : rawSubject
        return ManagedModelFile.Account(
            subject: subject,
            email: label,
            clientID: "",
            region: provider.supportsRegionSelection ? (region ?? .defaultRegion).rawValue : nil,
            keyHash: nil,
        )
    }

    // MARK: Token Verification (OpenCode Zen & Fireworks Nexus)

    static func verifyToken(
        for provider: SubscriptionProvider,
        token: String,
        client: any HTTPClient,
    ) async throws -> (account: ManagedModelFile.Account, models: [ManagedModelFile.Model]) {
        switch provider {
        case .openCodeZen:
            return try await verifyOpenCodeZen(token: token, client: client)
        case .fireworksNexus:
            return try await verifyFireworksNexus(token: token, client: client)
        default:
            throw SubscriptionError.signInUnavailable
        }
    }

    private static func verifyOpenCodeZen(
        token: String,
        client: any HTTPClient,
    ) async throws -> (account: ManagedModelFile.Account, models: [ManagedModelFile.Model]) {
        let headers: [String: String] = [
            "Accept": "application/json",
            "Authorization": "Bearer \(token)",
            "User-Agent": SubscriptionIdentity.userAgent,
            SubscriptionIdentity.openCodeSessionHeader: UUID().uuidString.lowercased(),
        ]
        let (response, data) = try await client.request(
            url: URL(string: "https://opencode.ai/console/api/v2/me")!,
            method: "GET",
            headers: headers,
            body: nil,
        )
        guard (200 ..< 300).contains(response.statusCode) else {
            let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
            throw SubscriptionRequestFailure.error(status: response.statusCode, details: .init(root), provider: .openCodeZen)
        }
        let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let container = (root["data"] as? [String: Any]) ?? root
        let workspace = container["workspace"] as? [String: Any]
        let workspaceID = ((workspace?["id"] as? String)
            ?? (container["workspace_id"] as? String)
            ?? (container["id"] as? String))?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let workspaceName = ((workspace?["name"] as? String)
            ?? (container["workspace_name"] as? String)
            ?? (container["name"] as? String))?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? ""
        let subject = workspaceID ?? SubscriptionIdentity.sha256Hex(token)
        let account = ManagedModelFile.Account(subject: subject, email: workspaceName, clientID: "", region: nil, keyHash: nil)
        let catalog = bundledModels(for: .openCodeZen, storeID: OpenCodePlan.zen.id).map { convert($0, isEnabled: false) }
        let initial = initialEnabledModels(for: .openCodeZen, storeID: OpenCodePlan.zen.id, catalog: catalog)
        return (account, initial)
    }

    private static func verifyFireworksNexus(
        token: String,
        client: any HTTPClient,
    ) async throws -> (account: ManagedModelFile.Account, models: [ManagedModelFile.Model]) {
        let headers: [String: String] = [
            "Accept": "application/json",
            "Authorization": "Bearer \(token)",
            "User-Agent": SubscriptionIdentity.userAgent,
        ]
        let (response, data) = try await client.request(
            url: URL(string: "\(FireworksNexus.rootURL)/v1/models")!,
            method: "GET",
            headers: headers,
            body: nil,
        )
        guard (200 ..< 300).contains(response.statusCode) else {
            let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
            if response.statusCode == 401 {
                throw SubscriptionError.requestRefused(String(localized: "This authorization token wasn't accepted. Check the token and try again."))
            }
            throw SubscriptionRequestFailure.error(status: response.statusCode, details: .init(root), provider: .fireworksNexus)
        }
        let account = ManagedModelFile.Account(
            subject: SubscriptionIdentity.sha256Hex(token),
            email: "",
            clientID: "",
            region: nil,
            keyHash: nil,
        )
        let catalog = bundledModels(for: .fireworksNexus, storeID: FireworksNexus.providerId).map { convert($0, isEnabled: false) }
        let initial = initialEnabledModels(for: .fireworksNexus, storeID: FireworksNexus.providerId, catalog: catalog)
        return (account, initial)
    }

    // MARK: Helpers

    private static func extraString(_ credentials: OAuthCredentials, keys: [String]) -> String? {
        for key in keys {
            if case let .string(raw)? = credentials.extras[key],
               let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            {
                return cleaned
            }
        }
        return nil
    }

    private static func ordered(_ models: [KWWKAI.Model], for provider: SubscriptionProvider, storeID: String) -> [KWWKAI.Model] {
        var seen: Set<String> = []
        let unique = models.filter { seen.insert($0.id.lowercased()).inserted }
        let preferredFirst: String? = switch provider {
        case .chatGPT: "gpt-6.1-sol"
        case .claude: "claude-opus-4-8"
        case .githubCopilot: "gpt-5.5"
        case .cursor: "default"
        case .devin: DevinModels.defaultModelId
        case .kiro: KiroModels.defaultModelId
        case .qoder: QoderModels.defaultModelId
        case .workBuddy: WorkBuddyModels.defaultModelId(for: WorkBuddySite.site(id: storeID) ?? .international)
        case .trae: TraeModels.defaultModelId
        case .raccoon: RaccoonModels.defaultModelId
        case .kimiCode: "kimi-for-coding"
        case .xai: "grok-4.3"
        case .googleAIUltra: "gemini-4-hydrogen"
        case .zai: "glm-5.3"
        case .openCodeZen: OpenCodePlan.zen.defaultModel
        case .fireworksNexus: FireworksNexus.defaultModelId
        case .openRouter, .openCodeGo: nil
        }
        guard let preferredFirst,
              let index = unique.firstIndex(where: { $0.id.lowercased() == preferredFirst.lowercased() }),
              index > 0
        else { return unique }
        var reordered = unique
        let item = reordered.remove(at: index)
        reordered.insert(item, at: 0)
        return reordered
    }
}
