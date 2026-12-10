import ChatClientKit
import Foundation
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

enum TranslationModelOption: Identifiable, Equatable {
    case privateCloudCompute
    case cloud(CloudModel)

    static let privateCloudComputeDisplayName = "Apple Intelligence PCC"
    var isPrivateCloudCompute: Bool { if case .privateCloudCompute = self { true } else { false } }
    var usesDeveloperRole: Bool { if case let .cloud(model) = self { model.capabilities.contains(.developerRole) } else { false } }
    var supportsTools: Bool { if case let .cloud(model) = self { model.capabilities.contains(.tool) } else { true } }

    var id: String {
        switch self {
        case .privateCloudCompute: PrivateCloudComputeIdentity.modelIdentifier
        case let .cloud(model): model.id
        }
    }

    var displayName: String {
        switch self {
        case .privateCloudCompute: Self.privateCloudComputeDisplayName
        case let .cloud(model): model.name.isEmpty ? model.model_identifier : model.name
        }
    }

    var requestModelIdentifier: String {
        switch self {
        case .privateCloudCompute: PrivateCloudComputeIdentity.modelIdentifier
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

func scanTranslationModels(
    cloudModels: [CloudModel]? = nil,
    privateCloudComputeEnabled: Bool? = nil,
    privateCloudComputeAvailable: Bool? = nil,
) -> [TranslationModelOption] {
    var options: [TranslationModelOption] = []
    if privateCloudComputeEnabled ?? readSharedPrivateCloudComputeEnabled(),
       privateCloudComputeAvailable ?? isPrivateCloudComputeAvailableForTranslation()
    {
        options.append(.privateCloudCompute)
    }
    options.append(contentsOf: (cloudModels ?? scanCloudModels()).map(TranslationModelOption.cloud))
    return options
}
