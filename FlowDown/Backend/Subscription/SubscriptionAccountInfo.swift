import Foundation
import Storage

/// What the pages show of an account.
struct SubscriptionAccountInfo: Identifiable, Hashable {
    enum State: Hashable { case signedIn, notSignedInHere, expired }

    struct Model: Identifiable, Hashable {
        /// `SubscriptionModelID`, what the model picker chooses.
        let id: String
        let name: String
        let capabilities: Set<ModelCapabilities>
        var isOn = true

        /// What somebody can do with it, in the words of the model list. How it is spoken to is nothing to choose here.
        var capabilitiesText: String {
            [ModelCapabilities.visual, .tool].filter(capabilities.contains).map { String(localized: $0.title) }.joinedWithLocalizedComma()
        }
    }

    let id: String
    let provider: SubscriptionProvider
    let email: String
    let region: SubscriptionRegion?
    let keyHash: String?
    var state: State
    var models: [Model]

    var usageURL: URL {
        provider.usageURL(for: ManagedModelFile.Account(
            subject: "",
            email: email,
            clientID: "",
            region: region?.rawValue,
            keyHash: keyHash,
        ))
    }
}

extension SubscriptionAccountInfo {
    /// Nil for a provider only a newer FlowDown knows.
    init?(_ file: ManagedModelFile, state: SubscriptionSessions.State) {
        guard let provider = SubscriptionProvider(rawValue: file.provider) else { return nil }
        id = file.objectId
        self.provider = provider
        email = file.account.email
        region = file.account.region.flatMap(SubscriptionRegion.init(rawValue:))
        keyHash = file.account.keyHash
        self.state = switch state {
        case .signedIn: .signedIn
        case .signedOut: .notSignedInHere
        case .expired: .expired
        }
        models = file.models.map { model in
            Model(
                id: SubscriptionModelID(accountID: file.objectId, modelIdentifier: model.identifier).id,
                name: model.name, capabilities: model.capabilities, isOn: model.isEnabled,
            )
        }
    }

    /// Nil while signed in.
    var problem: String? {
        switch state {
        case .signedIn: nil
        case .notSignedInHere: String(localized: "Not Signed In on This Device")
        case .expired: String(localized: "Sign-In Expired")
        }
    }

    /// Account email/label, or the region label for regional providers when no account email exists.
    var identityLabel: String {
        if let nonEmpty = email.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty { return nonEmpty }
        if provider.supportsRegionSelection, let region { return region.localizedTitle }
        return ""
    }

    /// Signed-in status description shown on the account page.
    var accountStatusText: String {
        switch provider {
        case .chatGPT:
            String(localized: "Using \(provider.title) Plan")
        case .openRouter:
            String(localized: "Using OpenRouter")
        case .kimiCode:
            switch region {
            case .global: String(localized: "Using Kimi Code Plan (Global)")
            case .china: String(localized: "Using Kimi Code Plan (China Mainland)")
            case nil: String(localized: "Using \(provider.title) Plan")
            }
        case .openCodeGo:
            String(localized: "Using OpenCode Go")
        default:
            if provider.supportsRegionSelection, let region {
                String(localized: "Using \(provider.title) (\(region.localizedTitle))")
            } else {
                String(localized: "Using \(provider.title)")
            }
        }
    }

    /// Signed-in group title shown in the conversation model picker.
    var pickerUsingTitle: String {
        switch provider {
        case .chatGPT, .kimiCode:
            String(localized: "Using \(provider.title) Plan")
        case .openRouter:
            String(localized: "Using OpenRouter")
        case .openCodeGo:
            String(localized: "Using OpenCode Go")
        default:
            String(localized: "Using \(provider.title)")
        }
    }

    var listDescription: String {
        let count = models.count(where: \.isOn)
        let models = count == 1 ? String(localized: "1 model") : String(localized: "\(count) models")
        return [identityLabel, problem ?? models].filter { !$0.isEmpty }.joinedWithLocalizedComma()
    }

    var menuSubject: MenuSubject { .subscriptionAccount(MenuSubscriptionAccountRef(id: id, displayName: provider.title)) }

    func matches(_ searchKey: String) -> Bool {
        guard !searchKey.isEmpty else { return true }
        let regionTerms = region.map { [$0.localizedTitle, provider.regionHostLabel(for: $0)] } ?? []
        return ([provider.title, email] + regionTerms + models.map(\.name))
            .contains { $0.localizedCaseInsensitiveContains(searchKey) }
    }
}
