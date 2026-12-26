import Combine
import UIKit

/// What the pages need from whatever keeps the accounts and signs in. They know nothing of tokens, files or requests.
@MainActor
protocol SubscriptionAccountStore: AnyObject {
    var accounts: CurrentValueSubject<[SubscriptionAccountInfo], Never> { get }

    /// Opens the provider's sign-in window over `controller`. `accountID` is nil to add an account.
    /// Throws `CancellationError` when the person closes the window or leaves the page.
    func signIn(to provider: SubscriptionProvider, accountID: SubscriptionAccountInfo.ID?, from controller: UIViewController) async throws -> SubscriptionSignIn
    func signOut(accountID: SubscriptionAccountInfo.ID)
    func remove(accountID: SubscriptionAccountInfo.ID)
    func setModel(_ modelID: SubscriptionAccountInfo.Model.ID, isOn: Bool, accountID: SubscriptionAccountInfo.ID)
}

struct SubscriptionSignIn {
    let accountID: SubscriptionAccountInfo.ID
    /// The first sign-in to this provider ever, which is followed by a word on whose plan is used now.
    let isFirst: Bool
}

@MainActor
enum SubscriptionAccounts {
    /// Without one, nothing about subscriptions is shown.
    static let store: SubscriptionAccountStore? = {
        #if DEBUG
            return SubscriptionPrototype.shared
        #else
            return nil
        #endif
    }()

    static var all: [SubscriptionAccountInfo] { store?.accounts.value ?? [] }
    static func account(_ id: SubscriptionAccountInfo.ID) -> SubscriptionAccountInfo? { all.first { $0.id == id } }

    /// Nil when it was cancelled or failed. Only a failure says something.
    static func signIn(to provider: SubscriptionProvider, accountID: SubscriptionAccountInfo.ID? = nil, from controller: UIViewController) async -> SubscriptionSignIn? {
        do {
            let result = try await store?.signIn(to: provider, accountID: accountID, from: controller)
            if accountID != nil { Indicator.present(title: "Signed In", referencingView: controller.view) }
            return result
        } catch is CancellationError {
            return nil
        } catch {
            controller.presentSettingAlert(title: "Sign-In Failed", message: "\(error.localizedDescription)", allowSimpleDispose: true)
            return nil
        }
    }

    static func manageUsage(of provider: SubscriptionProvider, from controller: UIViewController) {
        Indicator.present(provider.usageURL, referencedView: controller.view)
    }
}
