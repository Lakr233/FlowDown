import Foundation
import Storage

enum WelcomeExperience {
    static let seenVersionKey = "WelcomeExperience.lastSeenVersion"
    static let pendingCloudModelKey = "WelcomeExperience.pendingCloudModel"
    static var currentVersion: String { "0" }
    static var shouldPresent: Bool { shouldPresent(defaults: .standard) }

    static func shouldPresent(defaults: UserDefaults) -> Bool { defaults.string(forKey: seenVersionKey) != currentVersion }
    static func markPresented(defaults: UserDefaults = .standard) { defaults.set(currentVersion, forKey: seenVersionKey) }

    static func shouldPresentAtLaunch(defaults: UserDefaults = .standard, hasExistingModel: () -> Bool) -> Bool {
        guard shouldPresent(defaults: defaults) else { return false }
        guard !hasExistingModel() else {
            markPresented(defaults: defaults)
            return false
        }
        return true
    }

    static var hasExistingModel: Bool {
        !SubscriptionAccountStore.shared.accounts.value.isEmpty
            || hasExistingModel(cloudModels: ModelManager.shared.cloudModels.value, localModelCount: ModelManager.shared.localModels.value.count)
    }

    static func hasExistingModel(cloudModels: [CloudModel], localModelCount: Int) -> Bool {
        localModelCount > 0 || cloudModels.contains { !isBlank($0) }
    }

    static func isBlank(_ model: CloudModel) -> Bool {
        model.model_identifier.isEmpty && model.endpoint.isEmpty && model.token.isEmpty && model.name.isEmpty
    }

    static func pendingCloudModel(defaults: UserDefaults = .standard) -> CloudModel.ID? {
        defaults.string(forKey: pendingCloudModelKey)
    }

    static func setPendingCloudModel(_ identifier: CloudModel.ID?, defaults: UserDefaults = .standard) {
        if let identifier { defaults.set(identifier, forKey: pendingCloudModelKey) } else { defaults.removeObject(forKey: pendingCloudModelKey) }
    }

    private nonisolated(unsafe) static var hasDiscardedAtLaunch = false

    static func discardBlankPendingCloudModelAtLaunch() {
        guard !hasDiscardedAtLaunch else { return }
        hasDiscardedAtLaunch = true
        discardBlankPendingCloudModel()
    }

    @discardableResult
    static func discardBlankPendingCloudModel(
        defaults: UserDefaults = .standard,
        lookup: (CloudModel.ID) -> CloudModel? = { ModelManager.shared.cloudModel(identifier: $0) },
        remove: (CloudModel.ID) -> Void = { ModelManager.shared.removeCloudModel(identifier: $0) },
    ) -> Bool {
        guard let id = pendingCloudModel(defaults: defaults) else { return false }
        setPendingCloudModel(nil, defaults: defaults)
        guard let model = lookup(id), isBlank(model) else { return false }
        remove(id)
        return true
    }
}
