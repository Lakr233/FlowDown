//
//  Models.swift
//  FlowDownTranslationProvider
//
//  Created by qaq on 13/12/2025.
//

import ChatClientKit
import Foundation
@preconcurrency import Storage

enum TranslationModelOption: Identifiable, Equatable {
    case privateCloudCompute
    case cloud(CloudModel)

    static let privateCloudComputeDisplayName = "Apple Intelligence PCC"

    var id: String {
        switch self {
        case .privateCloudCompute:
            PrivateCloudComputeIdentity.modelIdentifier
        case let .cloud(model):
            model.id
        }
    }

    var displayName: String {
        switch self {
        case .privateCloudCompute:
            Self.privateCloudComputeDisplayName
        case let .cloud(model):
            model.name.isEmpty ? model.model_identifier : model.name
        }
    }

    var supportsTools: Bool {
        switch self {
        case .privateCloudCompute:
            true
        case let .cloud(model):
            model.capabilities.contains(.tool)
        }
    }

    var isPrivateCloudCompute: Bool {
        if case .privateCloudCompute = self {
            return true
        }
        return false
    }
}

func scanCloudModels(directory: URL? = AppGroup.sharedCloudModelsURL) -> [CloudModel] {
    guard let dir = directory else {
        return []
    }
    guard let list = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else {
        return []
    }
    var build = [CloudModel]()
    let decoder = PropertyListDecoder()
    for item in list.sorted() {
        guard let data = try? Data(contentsOf: dir.appendingPathComponent(item)),
              let object = try? decoder.decode(CloudModel.self, from: data)
        else {
            continue
        }
        build.append(object)
    }
    return build
}

/// Reads the Private Cloud Compute switch written by the main app into the App Group.
/// Defaults to `true` when the file is absent, matching `ModelManager.privateCloudComputeEnabled`.
func readSharedPrivateCloudComputeEnabled(from url: URL? = AppGroup.sharedPrivateCloudComputeEnabledURL) -> Bool {
    guard let url,
          let data = try? Data(contentsOf: url)
    else { return true }
    let value = String(decoding: data, as: UTF8.self)
        .trimmingCharacters(in: .whitespacesAndNewlines)
        .lowercased()
    if value == "0" || value == "false" {
        return false
    }
    return true
}

/// Reads the Structured Translation switch written by the main app into the App Group.
/// Defaults to `false` when the file is absent.
func readSharedStructuredTranslationEnabled(
    from url: URL? = AppGroup.sharedStructuredTranslationEnabledURL,
) -> Bool {
    guard let url,
          let data = try? Data(contentsOf: url)
    else { return false }
    let value = String(decoding: data, as: UTF8.self)
        .trimmingCharacters(in: .whitespacesAndNewlines)
        .lowercased()
    return value == "1" || value == "true"
}

func isPrivateCloudComputeAvailableForTranslation() -> Bool {
    #if DEBUG
        if let raw = ProcessInfo.processInfo.environment["FLOWDOWN_PCC_FIXTURE"],
           !raw.isEmpty
        {
            return raw != "deviceNotEligible" && raw != "systemNotReady"
        }
    #endif
    #if compiler(>=6.4)
        if #available(iOS 27.0, macCatalyst 27.0, *) {
            return PrivateCloudComputeModel.shared.availabilityState.isAvailable
        }
    #endif
    return false
}

func scanTranslationModels(
    cloudModels: [CloudModel]? = nil,
    privateCloudComputeEnabled: Bool? = nil,
    privateCloudComputeAvailable: Bool? = nil,
) -> [TranslationModelOption] {
    var options: [TranslationModelOption] = []
    let pccEnabled = privateCloudComputeEnabled ?? readSharedPrivateCloudComputeEnabled()
    let pccAvailable = privateCloudComputeAvailable ?? isPrivateCloudComputeAvailableForTranslation()
    if pccEnabled, pccAvailable {
        options.append(.privateCloudCompute)
    }
    let scannedCloud = cloudModels ?? scanCloudModels()
    options.append(contentsOf: scannedCloud.map(TranslationModelOption.cloud))
    return options
}
