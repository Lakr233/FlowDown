//
//  ModelManager.swift
//  FlowDown
//
//  Created by 秋星桥 on 1/27/25.
//

import AlertController
import ChatClientKit
import Combine
import ConfigurableKit
import Foundation
import MLX
import OrderedCollections
import Storage
import UIKit

class ModelManager: NSObject {
    static let shared = ModelManager()
    static let flowdownModelConfigurationExtension = "fdmodel"
    static let appleIntelligenceEnabledKey = "Model.Inference.AppleIntelligence.Enabled"

    typealias ModelIdentifier = String
    typealias LocalModelIdentifier = LocalModel.ID
    typealias CloudModelIdentifier = CloudModel.ID
    typealias ChatServiceFactory = (
        _ identifier: ModelIdentifier,
        _ additionalBodyField: [String: Any]
    ) throws -> any ChatService

    let localModelDir: URL
    let localModelDownloadTempDir: URL

    var localModels: CurrentValueSubject<[LocalModel], Never> = .init([])
    var cloudModels: CurrentValueSubject<[CloudModel], Never> = .init([])

    let modelChangedPublisher: PassthroughSubject<Void, Never> = .init()

    let encoder = PropertyListEncoder()
    let decoder = PropertyListDecoder()

    var chatServiceFactory: ChatServiceFactory?
    var gpuSupportProvider: () -> Bool = { MLX.GPU.isSupported }
    /// The one serial path every on-device request (MLX and the Apple
    /// Foundation Model) runs through.
    var localInferenceQueue: LocalInferenceQueue = .shared
    /// Overrides which models count as on-device; tests only.
    var onDeviceModelPredicate: ((ModelIdentifier) -> Bool)?
    var dateProvider: () -> Date = { Date() }

    @TypedStorage(key: "Model.Inference.Prompt.Default", defaultValue: PromptType.complete)
    var defaultPrompt: PromptType
    @TypedStorage(key: "Model.Inference.Prompt.Additional", defaultValue: "")
    var additionalPrompt: String {
        didSet { dumpAdditionalPromptToAppGroup() }
    }

    @TypedStorage(
        key: ModelManager.appleIntelligenceEnabledKey,
        defaultValue: true,
    )
    var appleIntelligenceEnabled: Bool

    @TypedStorage(
        key: ModelManager.privateCloudComputeEnabledKey,
        defaultValue: true,
    )
    var privateCloudComputeEnabled: Bool {
        didSet { dumpPrivateCloudComputeEnabledToAppGroup() }
    }

    @TypedStorage(key: "Model.Default.Conversation", defaultValue: "")
    // swiftformat:disable:next redundantFileprivate
    fileprivate var defaultModelForConversation: String {
        didSet { checkDefaultModels() }
    }

    @TypedStorage(key: "Model.ChatInterface.IncludeDynamicSystemInfo", defaultValue: true)
    var includeDynamicSystemInfo: Bool
    var includeDynamicSystemInfoKey: String {
        _includeDynamicSystemInfo.key
    }

    var cancellables: Set<AnyCancellable> = []

    override private convenience init() {
        let base = FileManager.default
            .urls(for: .documentDirectory, in: .userDomainMask)
            .first!
        self.init(
            localModelDir: base.appendingPathComponent("Models.Local"),
            localModelDownloadTempDir: base.appendingPathComponent("Models.Local.Temp"),
        )
    }

    init(
        localModelDir: URL,
        localModelDownloadTempDir: URL,
    ) {
        assert(LocalModelIdentifier.self == ModelIdentifier.self)
        assert(CloudModelIdentifier.self == ModelIdentifier.self)

        self.localModelDir = localModelDir
        self.localModelDownloadTempDir = localModelDownloadTempDir

        super.init()

        try? FileManager.default.createDirectory(
            at: localModelDir,
            withIntermediateDirectories: true,
            attributes: nil,
        )
        try? FileManager.default.createDirectory(
            at: localModelDownloadTempDir,
            withIntermediateDirectories: true,
            attributes: nil,
        )

        localModels.send(scanLocalModels())
        cloudModels.send(scanCloudModels())

        // make sure after scan!
        Publishers.CombineLatest(
            localModels,
            cloudModels,
        )
        .ensureMainThread()
        .sink { [weak self] _ in
            self?.modelChangedPublisher.send(())
            self?.checkDefaultModels()
        }
        .store(in: &cancellables)

        cloudModels
            .throttle(for: .seconds(1), scheduler: DispatchQueue.global(), latest: true)
            .sink { [weak self] _ in
                self?.dumpEligibleModelsToAppGroup()
            }
            .store(in: &cancellables)
        // Mirror the stored values at launch.
        dumpAdditionalPromptToAppGroup()
        dumpPrivateCloudComputeEnabledToAppGroup()

        NotificationCenter.default.publisher(for: SyncEngine.CloudModelChanged)
            .debounce(for: .seconds(2), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                logger.infoFile("Recived SyncEngine.CloudModelChanged")
                guard let self else { return }
                cloudModels.send(scanCloudModels())
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: SyncEngine.LocalDataDeleted)
            .debounce(for: .seconds(2), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                logger.infoFile("Recived SyncEngine.LocalDataDeleted")
                guard let self else { return }
                cloudModels.send(scanCloudModels())
            }
            .store(in: &cancellables)

        Self.defaultPromptConfigurableObject.whenValueChange(type: PromptType.RawValue.self) { [weak self] output in
            guard let output, let value = PromptType(rawValue: output) else { return }
            self?.defaultPrompt = value
        }
    }

    func checkDefaultModels() {
        defer { modelChangedPublisher.send() }

        let appleIntelligenceId: String? = if #available(iOS 26.0, macCatalyst 26.0, *) {
            AppleIntelligenceModel.shared.modelIdentifier
        } else {
            nil
        }
        if !defaultModelForConversation.isEmpty,
           localModel(identifier: defaultModelForConversation) == nil,
           cloudModel(identifier: defaultModelForConversation) == nil,
           !(appleIntelligenceId != nil && defaultModelForConversation == appleIntelligenceId),
           defaultModelForConversation != PrivateCloudComputeCenter.modelIdentifier
        {
            Logger.model.debugFile("reset defaultModelForConversation due to not found")
            defaultModelForConversation = ""
        }
    }

    func modelName(identifier: ModelIdentifier?) -> String {
        guard let identifier else { return "-" }
        if #available(iOS 26.0, macCatalyst 26.0, *), identifier == AppleIntelligenceModel.shared.modelIdentifier {
            return AppleIntelligenceModel.shared.modelDisplayName
        }
        if identifier == PrivateCloudComputeCenter.modelIdentifier {
            return AppleIntelligenceModelNames.privateCloudComputeModel
        }
        return cloudModel(identifier: identifier)?.modelFullName
            ?? localModel(identifier: identifier)?.model_identifier
            ?? "-"
    }

    func modelCapabilities(identifier: ModelIdentifier) -> Set<ModelCapabilities> {
        if #available(iOS 26.0, macCatalyst 26.0, *), identifier == AppleIntelligenceModel.shared.modelIdentifier {
            // no endpoint
            return [.tool]
        }
        if identifier == PrivateCloudComputeCenter.modelIdentifier {
            // Tools go through the same bridge as the on-device model; images
            // are not sent to either Apple model yet.
            return [.tool]
        }
        if let cloudModel = cloudModel(identifier: identifier) {
            return cloudModel.capabilities
        }
        if let localModel = localModel(identifier: identifier) {
            return localModel.capabilities
        }
        return []
    }

    func modelContextLength(identifier: ModelIdentifier) -> Int {
        if #available(iOS 26.0, macCatalyst 26.0, *), identifier == AppleIntelligenceModel.shared.modelIdentifier {
            // Apple Intelligence: context length is not public, use a safe default
            return 8192
        }
        if identifier == PrivateCloudComputeCenter.modelIdentifier {
            return PrivateCloudComputeIdentity.contextLength
        }
        if let cloudModel = cloudModel(identifier: identifier) {
            return cloudModel.context.rawValue
        }
        if let localModel = localModel(identifier: identifier) {
            return localModel.context.rawValue
        }
        return 8192
    }

    func importModels(at urls: [URL], controller: UIViewController) {
        Indicator.progress(
            title: "Importing Model",
            controller: controller,
        ) { completionHandler in
            assert(!Thread.isMainThread)
            var success: [String] = []
            var errors: [String] = []
            for url in urls {
                if url.pathExtension.lowercased() == "zip" {
                    let result = ModelManager.shared.unpackAndImport(modelAt: url)
                    switch result {
                    case let .success(model):
                        success.append(model.model_identifier)
                    case let .failure(error):
                        errors.append(error.localizedDescription)
                    }
                    continue
                }
                if url.pathExtension.lowercased() == "plist" || url.pathExtension.lowercased() == "fdmodel" {
                    do {
                        let model = try ModelManager.shared.importCloudModel(at: url)
                        success.append(model.model_identifier)
                    } catch {
                        errors.append(error.localizedDescription)
                    }
                    continue
                }
                errors.append(url.lastPathComponent)
            }
            if let error = errors.first {
                throw NSError(domain: "ModelImport", code: -1, userInfo: [NSLocalizedDescriptionKey: error])
            }
            let count = success.count
            await completionHandler {
                let message = String(
                    format: String(localized: "Imported %d Models"),
                    count,
                )
                Indicator.present(title: "\(message)")
            }
        }
    }

    func dumpEligibleModelsToAppGroup() {
        let cloudModelsGroupSharingDir = AppGroup.sharedCloudModelsURL
        guard let cloudModelsGroupSharingDir else {
            Logger.model.errorFile("unable to determine app group location, skipping model sync")
            return
        }
        Logger.model.infoFile("syncing eligible model configurations to \(cloudModelsGroupSharingDir)")

        // due to limitations from appex
        // only cloud models are eligible for sharing via app group
        // and to be used in translation and keyboards
        if FileManager.default.fileExists(atPath: cloudModelsGroupSharingDir.path) {
            try? FileManager.default.removeItem(at: cloudModelsGroupSharingDir)
        }
        try? FileManager.default.createDirectory(at: cloudModelsGroupSharingDir, withIntermediateDirectories: true)
        lazy var encoder = PropertyListEncoder()
        for model in cloudModels.value {
            guard let data = try? encoder.encode(model) else {
                assertionFailure()
                continue
            }
            let url = cloudModelsGroupSharingDir
                .appendingPathComponent(model.id)
                .appendingPathExtension("plist")
            do {
                try data.write(to: url)
                Logger.model.infoFile("successfully write to \(url.path)")
            } catch {
                Logger.model.errorFile("unable to write on \(url.path) with error \(error.localizedDescription)")
            }
        }
    }

    /// Shares the Additional Prompt with the translation extension, which cannot read the app's settings.
    func dumpAdditionalPromptToAppGroup() {
        guard let url = AppGroup.sharedAdditionalPromptURL else {
            Logger.model.errorFile("unable to determine app group location, skipping additional prompt sync")
            return
        }
        do {
            try Self.writeSharedAdditionalPrompt(additionalPrompt, to: url)
        } catch {
            Logger.model.errorFile(
                "unable to write additional prompt on \(url.path) with error \(error.localizedDescription)"
            )
        }
    }

    /// Writes the trimmed prompt to `url`, or removes the file when the prompt is blank.
    static func writeSharedAdditionalPrompt(_ prompt: String, to url: URL) throws {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
            return
        }
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true,
        )
        try Data(trimmed.utf8).write(to: url, options: .atomic)
    }

    /// Shares the Private Cloud Compute switch with the translation extension, which cannot read the app's settings.
    func dumpPrivateCloudComputeEnabledToAppGroup() {
        guard let url = AppGroup.sharedPrivateCloudComputeEnabledURL else {
            Logger.model.errorFile("unable to determine app group location, skipping private cloud compute setting sync")
            return
        }
        do {
            try Self.writeSharedPrivateCloudComputeEnabled(privateCloudComputeEnabled, to: url)
        } catch {
            Logger.model.errorFile(
                "unable to write private cloud compute setting on \(url.path) with error \(error.localizedDescription)"
            )
        }
    }

    /// Writes `"1"` or `"0"` to `url` so extensions can read the Private Cloud Compute preference.
    static func writeSharedPrivateCloudComputeEnabled(_ enabled: Bool, to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true,
        )
        try Data((enabled ? "1" : "0").utf8).write(to: url, options: .atomic)
    }
}

extension ModelManager {
    func responseFormat(for identifier: ModelIdentifier) -> CloudModel.ResponseFormat {
        cloudModel(identifier: identifier)?.response_format ?? .default
    }

    func updateResponseFormat(
        for identifier: ModelIdentifier,
        to newFormat: CloudModel.ResponseFormat,
    ) {
        editCloudModel(identifier: identifier) { model in
            model.update(\.response_format, to: newFormat)
        }
    }
}

extension ModelManager.ModelIdentifier {
    static var defaultModelForConversation: Self {
        get { ModelManager.shared.defaultModelForConversation }
        set { ModelManager.shared.defaultModelForConversation = newValue }
    }
}
