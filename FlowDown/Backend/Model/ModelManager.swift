import ChatClientKit
import Combine
import ConfigurableKit
import Foundation
import FoundationModels
import MLX
import Storage
import UIKit

enum AppleIntelligenceModelNames {
    static let localModel = "Apple Intelligence Local"
    static let privateCloudComputeModel = "Private Cloud Compute"
    static var local: String { String(localized: "Local (Apple Intelligence Model)", defaultValue: "Local") }
    static var privateCloudCompute: String { String(localized: "Private Cloud Compute") }
}

enum AppleIntelligenceModelDescriptions {
    static var local: String { String(localized: "Runs entirely on this device. Works offline, and your conversations never leave it.") }
    static var privateCloudCompute: String { String(localized: "A larger model running on Apple's private cloud. Apple doesn't store your requests. Needs an internet connection and has a daily limit.") }
    static var sectionFooter: String { String(localized: "Apple Intelligence models are built into your system. No setup needed. Models you turn on here appear in the model menu.") }
    static func sectionFooter(isEntitled: Bool) -> String { isEntitled ? sectionFooter : sectionFooter + "\n" + PrivateCloudComputePresentation.notEntitledText }
    static func text(description: String, unavailableReason: String?) -> String {
        guard let unavailableReason, !unavailableReason.isEmpty else { return description }
        return description + "\n" + unavailableReason
    }
}

@available(iOS 26.0, macCatalyst 26.0, *)
extension AppleIntelligenceModel {
    var modelDisplayName: String { AppleIntelligenceModelNames.localModel }

    var availabilityDescription: String.LocalizationValue? {
        let availability = SystemLanguageModel.default.availability
        Logger.model.infoFile("[Apple Intelligence] availability: \(availability)")
        return switch availability {
        case .available: nil
        case .unavailable(.deviceNotEligible): "This device is not eligible for Apple Intelligence. Requires compatible hardware."
        case .unavailable(.appleIntelligenceNotEnabled): "Apple Intelligence is not enabled. Check your device settings."
        case .unavailable(.modelNotReady): "Apple Intelligence model is not ready. Try again later."
        case let .unavailable(other): "Apple Intelligence is unavailable: \(String(describing: other))"
        @unknown default: "Apple Intelligence availability is unknown."
        }
    }
}

class ModelManager: NSObject {
    static let shared = ModelManager()
    static let flowdownModelConfigurationExtension = "fdmodel"
    static let appleIntelligenceEnabledKey = "Model.Inference.AppleIntelligence.Enabled"
    static let privateCloudComputeEnabledKey = "Model.Inference.AppleIntelligence.Cloud.Enabled"
    static let retiredCloudReasoningEffortKey = "Model.Inference.AppleIntelligence.Cloud.ReasoningEffort"

    typealias ModelIdentifier = String
    typealias LocalModelIdentifier = LocalModel.ID
    typealias CloudModelIdentifier = CloudModel.ID
    typealias ChatServiceFactory = (_ identifier: ModelIdentifier, _ additionalBodyField: [String: Any]) throws -> any ChatService

    let localModelDir: URL
    let localModelDownloadTempDir: URL
    let localModelFolders: LocalModelFolders
    var localModelWatcher: LocalModelDirectoryWatcher?
    var localModels: CurrentValueSubject<[LocalModel], Never> = .init([])
    var cloudModels: CurrentValueSubject<[CloudModel], Never> = .init([])
    let modelChangedPublisher: PassthroughSubject<Void, Never> = .init()
    let secretStateChangedPublisher: PassthroughSubject<Void, Never> = .init()
    let cloudDataArea = CloudModelDataAreaBox()
    let encoder = PropertyListEncoder()

    var chatServiceFactory: ChatServiceFactory?
    var gpuSupportProvider: () -> Bool = { MLX.GPU.isSupported }
    /// Gets the copy of a package before it is checked and installed (tests).
    var unpackedPackageProbe: ((URL) -> Void)?
    var localInferenceQueue: LocalInferenceQueue = .shared
    var onDeviceModelPredicate: ((ModelIdentifier) -> Bool)?
    /// The accounts of subscriptions, whose models `cloudModel(identifier:)` knows and `cloudModels` never holds.
    var subscriptionAccounts: () -> [ManagedModelFile] = { [] }
    var subscriptionTokens: (any SubscriptionTokenProviding)?
    /// Why no request can go out with an account on this device, by its id.
    var subscriptionStatus: (_ accountID: String) -> SubscriptionError? = { _ in nil }
    var dateProvider: () -> Date = { Date() }

    @TypedStorage(key: "Model.Inference.Prompt.Default", defaultValue: PromptType.complete) var defaultPrompt: PromptType
    @TypedStorage(key: "Model.Inference.Prompt.Additional", defaultValue: "") var additionalPrompt: String { didSet { dumpAdditionalPromptToAppGroup() } }
    @TypedStorage(key: ModelManager.appleIntelligenceEnabledKey, defaultValue: true) var appleIntelligenceEnabled: Bool { didSet { dumpAppleIntelligenceEnabledToAppGroup() } }
    @TypedStorage(key: ModelManager.privateCloudComputeEnabledKey, defaultValue: true) var privateCloudComputeEnabled: Bool { didSet { dumpPrivateCloudComputeEnabledToAppGroup() } }
    @TypedStorage(key: "Model.Default.Conversation", defaultValue: "") fileprivate var defaultModelForConversation: String { didSet { checkDefaultModels() } }
    @TypedStorage(key: "Model.ChatInterface.IncludeDynamicSystemInfo", defaultValue: true) var includeDynamicSystemInfo: Bool
    var includeDynamicSystemInfoKey: String { _includeDynamicSystemInfo.key }
    var cancellables: Set<AnyCancellable> = []

    override private convenience init() {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let legacyLocalModelDir = documents.appendingPathComponent("Models.Local", isDirectory: true)
        let resolvedLocalModelDir = Self.resolveDefaultLocalModelDir(legacyDir: legacyLocalModelDir)
        let tempDir = documents.appendingPathComponent("Models.Local.Temp", isDirectory: true)
        if resolvedLocalModelDir.standardizedFileURL != legacyLocalModelDir.standardizedFileURL {
            SharedLocalStorageMigrator.migrateLocalModelsIfNeeded(from: legacyLocalModelDir, to: resolvedLocalModelDir)
        }
        self.init(
            localModelDir: resolvedLocalModelDir,
            localModelDownloadTempDir: tempDir,
            namesPackages: Self.namesPackages(in: resolvedLocalModelDir, legacyDir: legacyLocalModelDir),
        )
    }

    /// Whether models in `directory` get folders called after them. Never in the folder 5.x looks in too, which on a Mac is
    /// the only one: it deletes every folder there that is not called exactly like the identifier of its model.
    static func namesPackages(in directory: URL, legacyDir: URL) -> Bool {
        directory.resolvingSymlinksInPath().standardizedFileURL.path != legacyDir.resolvingSymlinksInPath().standardizedFileURL.path
    }

    /// Resolves the default `Models.Local` directory: on iOS, places it in `<group.wiki.qaq>/FlowDown/Models.Local`
    /// excluded from backups so `FlowDownFileProvider` can expose local MLX models in Files without bloating iCloud
    /// device backups; falls back to `Documents/Models.Local` on Mac Catalyst or when the App Group is unavailable.
    static func resolveDefaultLocalModelDir(
        legacyDir: URL,
        appGroupContainerURL: URL? = FileProviderBridgeContract.appGroupContainerURL(),
    ) -> URL {
        #if !targetEnvironment(macCatalyst)
            if let containerURL = appGroupContainerURL {
                let sharedDir = FileProviderBridgeContract.sharedLocalModelsURL(containerURL: containerURL)
                try? FileManager.default.createDirectory(at: sharedDir, withIntermediateDirectories: true)
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                var mutableDir = sharedDir
                try? mutableDir.setResourceValues(values)
                return sharedDir
            }
        #endif
        return legacyDir
    }

    init(localModelDir: URL, localModelDownloadTempDir: URL, namesPackages: Bool = false) {
        assert(LocalModelIdentifier.self == ModelIdentifier.self && CloudModelIdentifier.self == ModelIdentifier.self)
        self.localModelDir = localModelDir
        self.localModelDownloadTempDir = localModelDownloadTempDir
        localModelFolders = LocalModelFolders(directory: localModelDir, namesPackages: namesPackages)
        super.init()

        try? FileManager.default.createDirectory(at: localModelDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: localModelDownloadTempDir, withIntermediateDirectories: true)
        var downloadValues = URLResourceValues()
        downloadValues.isExcludedFromBackup = true
        var downloadDir = localModelDownloadTempDir
        try? downloadDir.setResourceValues(downloadValues)
        if localModelFolders.adoptPackageNames() > 0 { signalSharedFilesForLocalModelChange() }
        localModels.send(scanLocalModels())
        cloudModels.send(scanCloudModels())
        startWatchingLocalModelDirectory()

        Publishers.CombineLatest(localModels, cloudModels)
            .ensureMainThread()
            .sink { [weak self] _ in
                self?.modelChangedPublisher.send(())
                self?.checkDefaultModels()
            }
            .store(in: &cancellables)
        cloudModels.throttle(for: .seconds(1), scheduler: DispatchQueue.global(), latest: true)
            .sink { [weak self] _ in
                // The list is empty until the data area is open: what was shared before stays until it is sent again then.
                guard FDConvSession.rootState() != .opening else { return }
                self?.dumpEligibleModelsToAppGroup()
            }
            .store(in: &cancellables)
        dumpAdditionalPromptToAppGroup()
        dumpPrivateCloudComputeEnabledToAppGroup()
        dumpAppleIntelligenceEnabledToAppGroup()

        Self.defaultPromptConfigurableObject.whenValueChange(type: PromptType.RawValue.self) { [weak self] output -> Void in
            if let output, let value = PromptType(rawValue: output) { self?.defaultPrompt = value }
        }
    }

    deinit {
        localModelWatcher?.stop()
    }

    static func removeRetiredSettings(storage: KeyValueStorage = ConfigurableKit.storage) { storage.setValue(nil, forKey: retiredCloudReasoningEffortKey) }

    private var appleIntelligenceID: String? {
        if #available(iOS 26.0, macCatalyst 26.0, *) { return AppleIntelligenceModel.shared.modelIdentifier }
        return nil
    }

    func checkDefaultModels() {
        defer { modelChangedPublisher.send() }
        if !defaultModelForConversation.isEmpty,
           !shouldDeferDefaultModelReset(for: defaultModelForConversation),
           localModel(identifier: defaultModelForConversation) == nil,
           cloudModel(identifier: defaultModelForConversation) == nil,
           defaultModelForConversation != appleIntelligenceID,
           defaultModelForConversation != PrivateCloudComputeCenter.modelIdentifier
        {
            Logger.model.debugFile("reset defaultModelForConversation due to not found")
            defaultModelForConversation = ""
        }
    }

    /// The default model, or an empty id while it is not on this device. The stored choice stays for when it is back.
    var availableDefaultModel: ModelIdentifier {
        let id = defaultModelForConversation
        guard isFileModel(id) else { return id }
        if SubscriptionModels.isSubscriptionModel(id) { return cloudModel(identifier: id) == nil ? "" : id }
        let key = id.lowercased()
        let isAvailable = cloudModels.value.contains { $0.id.lowercased() == key } || localModels.value.contains { $0.id.lowercased() == key }
        return isAvailable ? id : ""
    }

    /// Whether `identifier` is of a model in a file, not one that comes with the system.
    func isFileModel(_ identifier: ModelIdentifier) -> Bool {
        !identifier.isEmpty && identifier != appleIntelligenceID && identifier != PrivateCloudComputeCenter.modelIdentifier
    }

    func clearDefaultModel(ifDeleted identifier: ModelIdentifier) {
        guard !identifier.isEmpty, defaultModelForConversation.lowercased() == identifier.lowercased() else { return }
        defaultModelForConversation = ""
    }

    /// For an account someone removed. One that is only not here yet keeps the choice (`waitsForSubscriptionModel`).
    func clearDefaultModel(ofSubscriptionAccount accountID: String) {
        guard SubscriptionModelID(defaultModelForConversation)?.accountID.lowercased() == accountID.lowercased() else { return }
        defaultModelForConversation = ""
    }

    func automaticSelectionCandidate() -> ModelIdentifier? {
        if let candidate = cloudModels.value.filter({ !$0.model_identifier.isEmpty }).randomElement() { return candidate.id }
        if let candidate = localModels.value.first(where: { !$0.model_identifier.isEmpty }) { return candidate.id }
        if appleIntelligenceEnabled, #available(iOS 26.0, macCatalyst 26.0, *), AppleIntelligenceModel.shared.isAvailable { return AppleIntelligenceModel.shared.modelIdentifier }
        return nil
    }

    func modelName(identifier: ModelIdentifier?) -> String {
        guard let identifier else { return "-" }
        if identifier == appleIntelligenceID { return AppleIntelligenceModelNames.localModel }
        if identifier == PrivateCloudComputeCenter.modelIdentifier { return AppleIntelligenceModelNames.privateCloudComputeModel }
        return cloudModel(identifier: identifier)?.modelFullName ?? localModel(identifier: identifier)?.model_identifier ?? "-"
    }

    func modelCapabilities(identifier: ModelIdentifier) -> Set<ModelCapabilities> {
        if identifier == appleIntelligenceID || identifier == PrivateCloudComputeCenter.modelIdentifier { return [.tool] }
        return cloudModel(identifier: identifier)?.capabilities ?? localModel(identifier: identifier)?.capabilities ?? []
    }

    func modelContextLength(identifier: ModelIdentifier) -> Int {
        if identifier == appleIntelligenceID { return 4096 }
        if identifier == PrivateCloudComputeCenter.modelIdentifier { return PrivateCloudComputeIdentity.contextLength }
        if SubscriptionModels.isSubscriptionModel(identifier) {
            if let route = kwwkNativeSubscriptionRoute(forModel: identifier) {
                let scope = KWWKModelFactory.providerScope(for: identifier)
                let nativeWindow = KWWKSubscriptionCatalog.kwwkModel(
                    identifier: route.modelIdentifier,
                    provider: route.provider,
                    region: route.region,
                    providerScope: scope,
                ).contextWindow
                if nativeWindow > 0 { return nativeWindow }
            }
            if let managedLength = SubscriptionModels.managedModel(for: identifier, in: subscriptionAccounts())?.contextLength, managedLength > 0 {
                return managedLength
            }
            return cloudModel(identifier: identifier)?.context.rawValue ?? 8192
        }
        return cloudModel(identifier: identifier)?.context.rawValue ?? localModel(identifier: identifier)?.context.rawValue ?? 8192
    }

    func responseFormat(for identifier: ModelIdentifier) -> CloudModel.ResponseFormat { cloudModel(identifier: identifier)?.response_format ?? .default }
    func updateResponseFormat(for identifier: ModelIdentifier, to newFormat: CloudModel.ResponseFormat) { editCloudModel(identifier: identifier) { $0.update(\.response_format, to: newFormat) } }

    func importModels(at urls: [URL], controller: UIViewController) {
        Indicator.progress(title: "Importing Model", controller: controller) { completionHandler in
            assert(!Thread.isMainThread)
            var success: [String] = []
            var errors: [String] = []
            for url in urls {
                switch url.pathExtension.lowercased() {
                case "zip", LocalModel.packageExtension:
                    switch ModelManager.shared.unpackAndImport(modelAt: url) {
                    case let .success(model): success.append(model.model_identifier)
                    case let .failure(error): errors.append(error.localizedDescription)
                    }
                case "plist", "fdmodel":
                    do { success.append(try ModelManager.shared.importCloudModel(at: url).model_identifier) } catch { errors.append(error.localizedDescription) }
                default: errors.append(url.lastPathComponent)
                }
            }
            if let error = errors.first { throw NSError.localized(error, domain: "ModelImport") }
            let count = success.count
            await completionHandler {
                let message = String(format: String(localized: "Imported %d Models"), count)
                Indicator.present(title: "\(message)")
            }
        }
    }

    func dumpEligibleModelsToAppGroup() {
        guard let dir = AppGroup.sharedCloudModelsURL else { return Logger.model.errorFile("unable to determine app group location, skipping model sync") }
        dumpEligibleModelsToAppGroup(into: dir)
    }

    func dumpEligibleModelsToAppGroup(into dir: URL) {
        Logger.model.infoFile("syncing eligible model configurations to \(dir)")
        try? FileManager.default.removeItem(at: dir)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = PropertyListEncoder()
        for model in cloudModels.value where !SubscriptionModels.isSubscriptionModel(model.id) {
            let hydrated = hydratedCloudModel(model)
            guard let data = try? encoder.encode(hydrated) else {
                assertionFailure()
                continue
            }
            let url = dir.appendingPathComponent(hydrated.id).appendingPathExtension("plist")
            do {
                try data.write(to: url)
                Logger.model.infoFile("successfully write to \(url.path)")
            } catch { Logger.model.errorFile("unable to write on \(url.path) with error \(error.logCode)") }
        }
    }

    func dumpEligibleSubscriptionAccountsToAppGroup() {
        guard SubscriptionAccountStore.shared.hasLoaded, FDConvSession.rootState() != .opening else { return }
        guard let dir = AppGroup.sharedSubscriptionAccountsURL else {
            return Logger.model.errorFile("unable to determine app group location, skipping subscription account sync")
        }
        dumpEligibleSubscriptionAccountsToAppGroup(into: dir, accounts: subscriptionAccounts())
    }

    /// Synchronizes sanitized non-secret `.fdmm` account metadata atomically into `dir` without wiping first, so
    /// concurrent reads by `FlowDownTranslationProvider` never observe a transient empty directory.
    func dumpEligibleSubscriptionAccountsToAppGroup(into dir: URL, accounts: [ManagedModelFile]? = nil) {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            return Logger.model.errorFile("unable to prepare subscription app group directory: \(error.logCode)")
        }

        let sourceAccounts = accounts ?? subscriptionAccounts()
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .xml
        var activeFileNames: Set<String> = []

        for account in sourceAccounts where SubscriptionProvider(rawValue: account.provider) != nil && SmallFileKind.isValidObjectId(account.objectId) {
            guard let raw = try? encoder.encode(account),
                  let validated = FilesManagedModelFile.withoutCredentials(raw)
            else {
                Logger.model.errorFile("refused to sync invalid or credential-bearing subscription account \(account.objectId)")
                continue
            }
            let fileName = "\(account.objectId).\(SmallFileKind.managedModel.fileExtension)"
            activeFileNames.insert(fileName.lowercased())
            let destination = dir.appendingPathComponent(fileName, isDirectory: false)
            if let existing = try? Data(contentsOf: destination), existing == validated {
                continue
            }
            do {
                try validated.write(to: destination, options: .atomic)
            } catch {
                Logger.model.errorFile("unable to write subscription account metadata: \(error.logCode)")
            }
        }

        for entry in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [] {
            guard !activeFileNames.contains(entry.lastPathComponent.lowercased()) else { continue }
            try? fm.removeItem(at: entry)
        }
    }

    private func syncToAppGroup(_ url: URL?, label: String, write: (URL) throws -> Void) {
        guard let url else { return Logger.model.errorFile("unable to determine app group location, skipping \(label) sync") }
        do { try write(url) } catch { Logger.model.errorFile("unable to write \(label) on \(url.path) with error \(error.logCode)") }
    }

    private static func writeSharedUTF8(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url, options: .atomic)
    }

    func dumpAdditionalPromptToAppGroup() {
        syncToAppGroup(AppGroup.sharedAdditionalPromptURL, label: "additional prompt") { try Self.writeSharedAdditionalPrompt(additionalPrompt, to: $0) }
    }

    static func writeSharedAdditionalPrompt(_ prompt: String, to url: URL) throws {
        guard let trimmed = prompt.nilIfEmpty else {
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
            return
        }
        try writeSharedUTF8(trimmed, to: url)
    }

    func dumpPrivateCloudComputeEnabledToAppGroup() {
        syncToAppGroup(AppGroup.sharedPrivateCloudComputeEnabledURL, label: "private cloud compute setting") { try Self.writeSharedPrivateCloudComputeEnabled(privateCloudComputeEnabled, to: $0) }
    }

    /// The keyboard does not use Apple Intelligence either when it is turned off here.
    func dumpAppleIntelligenceEnabledToAppGroup() {
        syncToAppGroup(AppGroup.sharedAppleIntelligenceEnabledURL, label: "Apple Intelligence setting") { try AppGroup.writeBool(appleIntelligenceEnabled, to: $0) }
    }

    static func writeSharedPrivateCloudComputeEnabled(_ enabled: Bool, to url: URL) throws { try writeSharedUTF8(enabled ? "1" : "0", to: url) }
}

extension ModelManager.ModelIdentifier {
    static var defaultModelForConversation: Self {
        get { ModelManager.shared.defaultModelForConversation }
        set { ModelManager.shared.defaultModelForConversation = newValue }
    }

    static var availableDefaultModel: Self { ModelManager.shared.availableDefaultModel }
}
