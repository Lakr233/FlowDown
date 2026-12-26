import Foundation
import Storage

/// What the pages show of an account.
struct SubscriptionAccountInfo: Identifiable, Hashable {
    enum State: Hashable { case signedIn, notSignedInHere, expired }

    struct Model: Identifiable, Hashable {
        let id: String
        let name: String
        let capabilities: Set<ModelCapabilities>
        var isOn = true

        /// As in the model list.
        var capabilitiesText: String {
            ModelCapabilities.allCases.filter(capabilities.contains).map { String(localized: $0.title) }.joinedWithLocalizedComma()
        }
    }

    let id: String
    let provider: SubscriptionProvider
    let email: String
    var state: State
    var models: [Model]
}

extension SubscriptionAccountInfo {
    /// Nil while signed in.
    var problem: String? {
        switch state {
        case .signedIn: nil
        case .notSignedInHere: String(localized: "Not Signed In on This Device")
        case .expired: String(localized: "Sign-In Expired")
        }
    }

    var listDescription: String {
        let count = models.count == 1 ? String(localized: "1 model") : String(localized: "\(models.count) models")
        return [email, problem ?? count].joinedWithLocalizedComma()
    }

    var menuSubject: MenuSubject { .subscriptionAccount(MenuSubscriptionAccountRef(id: id, displayName: provider.name)) }

    func matches(_ searchKey: String) -> Bool {
        searchKey.isEmpty || ([provider.name, email] + models.map(\.name)).contains { $0.localizedCaseInsensitiveContains(searchKey) }
    }
}
