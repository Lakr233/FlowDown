import ChatClientKit
import Foundation
import KWWKAI
@preconcurrency import Storage

struct TranslationSegment: Identifiable, Equatable, Hashable, Sendable {
    var id = UUID()
    let input: String
    let translated: String
}

struct CommonTranslationLanguage: Identifiable {
    let rawValue: String
    let localizedDescription: String
    var id: String { rawValue }
    var title: String { "\(localizedDescription) - \(rawValue)" }

    static var allCases: [Self] {
        [
            .init(rawValue: "العربية", localizedDescription: String(localized: "Arabic")),
            .init(rawValue: "Polski", localizedDescription: String(localized: "Polish")),
            .init(rawValue: "Deutsch", localizedDescription: String(localized: "German")),
            .init(rawValue: "Русский", localizedDescription: String(localized: "Russian")),
            .init(rawValue: "Français", localizedDescription: String(localized: "French")),
            .init(rawValue: "한국어", localizedDescription: String(localized: "Korean")),
            .init(rawValue: "Nederlands", localizedDescription: String(localized: "Dutch")),
            .init(rawValue: "Português (Brasil)", localizedDescription: String(localized: "Portuguese (Brazil)")),
            .init(rawValue: "日本語", localizedDescription: String(localized: "Japanese")),
            .init(rawValue: "ไทย", localizedDescription: String(localized: "Thai")),
            .init(rawValue: "Türkçe", localizedDescription: String(localized: "Turkish")),
            .init(rawValue: "Українська", localizedDescription: String(localized: "Ukrainian")),
            .init(rawValue: "Español (España)", localizedDescription: String(localized: "Spanish (Spain)")),
            .init(rawValue: "Italiano", localizedDescription: String(localized: "Italian")),
            .init(rawValue: "हिन्दी", localizedDescription: String(localized: "Hindi")),
            .init(rawValue: "Bahasa Indonesia", localizedDescription: String(localized: "Indonesian")),
            .init(rawValue: "English (US)", localizedDescription: String(localized: "English (US)")),
            .init(rawValue: "English (UK)", localizedDescription: String(localized: "English (UK)")),
            .init(rawValue: "Tiếng Việt", localizedDescription: String(localized: "Vietnamese")),
            .init(rawValue: "繁體中文", localizedDescription: String(localized: "Chinese (Mandarin, Traditional)")),
            .init(rawValue: "简体中文", localizedDescription: String(localized: "Chinese (Mandarin, Simplified)")),
        ]
    }
}

struct TranslationSubscriptionModel: Identifiable, Equatable, Sendable {
    let id: String
    let accountID: String
    let provider: SubscriptionProvider
    let hostLabel: String
    let modelIdentifier: String
    let displayName: String
    let endpoint: String
    let responseFormat: CloudModel.ResponseFormat
    let region: SubscriptionRegion?
    let capabilities: Set<ModelCapabilities>
    let mandatoryReasoning: Bool

    var omitsForcedToolChoice: Bool {
        if mandatoryReasoning || provider == .kimiCode { return true }
        if provider.isKWWKNative {
            let kwwkModel = KWWKSubscriptionCatalog.kwwkModel(
                identifier: modelIdentifier,
                provider: provider,
                region: region,
                providerScope: SubscriptionHTTPDefaults.providerScope(for: id),
            )
            if kwwkModel.compat?.forceAdaptiveThinking == true { return true }
        }
        return false
    }
}

enum TranslationModelOption: Identifiable, Equatable {
    case privateCloudCompute
    case subscription(TranslationSubscriptionModel)
    case cloud(CloudModel)

    static let privateCloudComputeDisplayName = "Private Cloud Compute"
    var isPrivateCloudCompute: Bool { if case .privateCloudCompute = self { true } else { false } }

    var usesDeveloperRole: Bool {
        switch self {
        case .privateCloudCompute: false
        case let .subscription(model): model.capabilities.contains(.developerRole)
        case let .cloud(model): model.capabilities.contains(.developerRole)
        }
    }

    var supportsTools: Bool {
        switch self {
        case .privateCloudCompute: true
        case let .subscription(model): model.capabilities.contains(.tool)
        case let .cloud(model): model.capabilities.contains(.tool)
        }
    }

    var omitsForcedToolChoice: Bool {
        switch self {
        case let .subscription(model): model.omitsForcedToolChoice
        case .privateCloudCompute, .cloud: false
        }
    }

    var hostLabel: String? {
        switch self {
        case let .subscription(model): model.hostLabel
        case .privateCloudCompute, .cloud: nil
        }
    }

    var id: String {
        switch self {
        case .privateCloudCompute: PrivateCloudComputeIdentity.modelIdentifier
        case let .subscription(model): model.id
        case let .cloud(model): model.id
        }
    }

    var displayName: String {
        switch self {
        case .privateCloudCompute: Self.privateCloudComputeDisplayName
        case let .subscription(model): model.displayName
        case let .cloud(model): model.name.isEmpty ? model.model_identifier : model.name
        }
    }

    var requestModelIdentifier: String {
        switch self {
        case .privateCloudCompute: PrivateCloudComputeIdentity.modelIdentifier
        case let .subscription(model): model.modelIdentifier
        case let .cloud(model): model.model_identifier
        }
    }
}

func scanCloudModels(directory: URL? = AppGroup.sharedCloudModelsURL) -> [CloudModel] {
    guard let dir = directory, let list = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return [] }
    let decoder = PropertyListDecoder()
    return list.sorted().compactMap { item in
        (try? Data(contentsOf: dir.appendingPathComponent(item))).flatMap { try? decoder.decode(CloudModel.self, from: $0) }
    }
}

func scanSubscriptionAccounts(directory: URL? = AppGroup.sharedSubscriptionAccountsURL) -> [ManagedModelFile] {
    guard let dir = directory, let list = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return [] }
    let accounts: [ManagedModelFile] = list.sorted().compactMap { item in
        guard item.lowercased().hasSuffix(".\(SmallFileKind.managedModel.fileExtension)") else { return nil }
        guard let data = try? Data(contentsOf: dir.appendingPathComponent(item)),
              case let .usable(account, _) = FilesManagedModelFile(data: data),
              SubscriptionProvider(rawValue: account.provider) != nil
        else { return nil }
        return account
    }
    return accounts.sorted { ($0.creation, $0.objectId) < ($1.creation, $1.objectId) }
}

struct SubscriptionModelScanResult: Equatable, Sendable {
    let models: [TranslationSubscriptionModel]
    let hasLockedCredentials: Bool
}

struct TranslationModelScanResult: Equatable {
    let options: [TranslationModelOption]
    let hasLockedSubscriptionCredentials: Bool
}

func defaultTranslationSubscriptionCredentialStore() -> any SubscriptionCredentialStoring {
    #if DEBUG
        if DebugSubscriptionServer.hasAnyOverride {
            return DebugChatGPTServer.credentials
        }
    #endif
    return SubscriptionCredentialKeychainStore.shared
}

func scanSubscriptionModelsWithStatus(
    directory: URL? = AppGroup.sharedSubscriptionAccountsURL,
    credentialStore: any SubscriptionCredentialStoring = defaultTranslationSubscriptionCredentialStore(),
) -> SubscriptionModelScanResult {
    let allAccounts = scanSubscriptionAccounts(directory: directory)
    guard !allAccounts.isEmpty else { return SubscriptionModelScanResult(models: [], hasLockedCredentials: false) }

    var signedInAccounts: [(account: ManagedModelFile, provider: SubscriptionProvider)] = []
    var hasLockedCredentials = false
    for account in allAccounts {
        guard let provider = SubscriptionProvider(rawValue: account.provider) else { continue }
        // Real-time Keychain check: preserve `.deviceLocked` instead of silently treating it as signed out.
        do {
            guard let credential = try credentialStore.credential(for: account.objectId),
                  credential.tokens != nil
            else { continue }
            signedInAccounts.append((account, provider))
        } catch SubscriptionError.deviceLocked {
            hasLockedCredentials = true
        } catch {
            continue
        }
    }

    let activeFiles = signedInAccounts.map(\.account)
    var result: [TranslationSubscriptionModel] = []
    for (account, provider) in signedInAccounts {
        let hostLabel = SubscriptionModels.hostLabel(for: account, among: activeFiles)
        let region = account.account.region.flatMap(SubscriptionRegion.init(rawValue:))
        for model in account.models where model.isEnabled && !model.identifier.isEmpty {
            let id = SubscriptionModelID(accountID: account.objectId, modelIdentifier: model.identifier).id
            let displayName = model.name.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? model.identifier
            result.append(TranslationSubscriptionModel(
                id: id,
                accountID: account.objectId,
                provider: provider,
                hostLabel: hostLabel,
                modelIdentifier: model.identifier,
                displayName: displayName,
                endpoint: provider.endpoint(for: model, account: account.account),
                responseFormat: provider.responseFormat(for: model),
                region: region,
                capabilities: model.capabilities.subtracting([.auditory]),
                mandatoryReasoning: model.mandatoryReasoning ?? false,
            ))
        }
    }
    return SubscriptionModelScanResult(models: result, hasLockedCredentials: hasLockedCredentials)
}

func scanSubscriptionModels(
    directory: URL? = AppGroup.sharedSubscriptionAccountsURL,
    credentialStore: any SubscriptionCredentialStoring = defaultTranslationSubscriptionCredentialStore(),
) -> [TranslationSubscriptionModel] {
    scanSubscriptionModelsWithStatus(directory: directory, credentialStore: credentialStore).models
}

func readSharedPrivateCloudComputeEnabled(from url: URL? = AppGroup.sharedPrivateCloudComputeEnabledURL) -> Bool {
    AppGroup.readBool(from: url, default: true)
}

func readSharedStructuredTranslationEnabled(from url: URL? = AppGroup.sharedStructuredTranslationEnabledURL) -> Bool {
    AppGroup.readBool(from: url, default: false)
}

func isPrivateCloudComputeAvailableForTranslation() -> Bool {
    #if DEBUG
        if let raw = ProcessInfo.processInfo.environment["FLOWDOWN_PCC_FIXTURE"], !raw.isEmpty {
            return raw != "deviceNotEligible" && raw != "systemNotReady"
        }
    #endif
    #if compiler(>=6.4)
        if #available(iOS 27.0, macCatalyst 27.0, *) { return PrivateCloudComputeModel.shared.availabilityState.isAvailable }
    #endif
    return false
}

func scanTranslationModelsWithStatus(
    cloudModels: [CloudModel]? = nil,
    subscriptionModels: [TranslationSubscriptionModel]? = nil,
    privateCloudComputeEnabled: Bool? = nil,
    privateCloudComputeAvailable: Bool? = nil,
) -> TranslationModelScanResult {
    var options: [TranslationModelOption] = []
    if privateCloudComputeEnabled ?? readSharedPrivateCloudComputeEnabled(),
       privateCloudComputeAvailable ?? isPrivateCloudComputeAvailableForTranslation()
    {
        options.append(.privateCloudCompute)
    }
    let subscriptionScan: SubscriptionModelScanResult = if let subscriptionModels {
        SubscriptionModelScanResult(models: subscriptionModels, hasLockedCredentials: false)
    } else {
        scanSubscriptionModelsWithStatus()
    }
    options.append(contentsOf: subscriptionScan.models.map(TranslationModelOption.subscription))
    options.append(contentsOf: (cloudModels ?? scanCloudModels()).map(TranslationModelOption.cloud))
    return TranslationModelScanResult(
        options: options,
        hasLockedSubscriptionCredentials: subscriptionScan.hasLockedCredentials,
    )
}

func scanTranslationModels(
    cloudModels: [CloudModel]? = nil,
    subscriptionModels: [TranslationSubscriptionModel]? = nil,
    privateCloudComputeEnabled: Bool? = nil,
    privateCloudComputeAvailable: Bool? = nil,
) -> [TranslationModelOption] {
    scanTranslationModelsWithStatus(
        cloudModels: cloudModels,
        subscriptionModels: subscriptionModels,
        privateCloudComputeEnabled: privateCloudComputeEnabled,
        privateCloudComputeAvailable: privateCloudComputeAvailable,
    ).options
}
