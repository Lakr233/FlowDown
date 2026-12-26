import UIKit

/// The same on every page: only a failure says something, closing the window does not.
extension SubscriptionAccountSource {
    /// Nil when it was closed or failed. `isAccountPageNext` leaves the word on whose plan is used to that page.
    @discardableResult
    func signIn(
        to provider: SubscriptionProvider, accountID: SubscriptionAccountInfo.ID? = nil, isAccountPageNext: Bool = false, from controller: UIViewController,
    ) async -> SignedIn? {
        do {
            let result = try await signIn(to: provider, accountID: accountID)
            if isAccountPageNext { return result }
            if result.isFirst, provider.announcesPlanOnFirstSignIn {
                Self.announcePlan(of: provider, on: controller)
            } else {
                Indicator.present(title: "Signed In", referencingView: controller.view)
            }
            return result
        } catch SubscriptionError.cancelled {
            return nil
        } catch {
            controller.presentSettingAlert(title: "Sign-In Failed", message: "\(error.localizedDescription)", allowSimpleDispose: true)
            return nil
        }
    }

    static func announcePlan(of provider: SubscriptionProvider, on controller: UIViewController) {
        controller.presentSettingAlert(
            title: "You're using your \(provider.title) plan",
            message: "Messages you send with these models use your \(provider.title) plan. Manage usage in your \(provider.title) settings.",
            confirmTitle: "Got it",
        )
    }

    func signOut(_ account: SubscriptionAccountInfo, from controller: UIViewController) {
        Task { await tellUnconfirmed(signOut(accountID: account.id), of: account.provider, on: controller) }
    }

    /// The page of the account closes meanwhile.
    func remove(_ account: SubscriptionAccountInfo, from controller: UIViewController) {
        let controller = controller.navigationController ?? controller
        Task { await tellUnconfirmed(remove(accountID: account.id), of: account.provider, on: controller) }
    }

    private func tellUnconfirmed(_ isConfirmed: Bool, of provider: SubscriptionProvider, on controller: UIViewController) {
        guard !isConfirmed else { return }
        controller.topPresentableController?.presentSettingAlert(
            title: "Sign Out",
            message: "You're signed out on this device, but OpenAI couldn't confirm it. You can also disconnect FlowDown in \(provider.title) settings.",
            allowSimpleDispose: true,
        )
    }

    static func manageUsage(of provider: SubscriptionProvider, from controller: UIViewController) {
        Indicator.present(provider.usageURL, referencedView: controller.view)
    }

    static func manageUsage(of account: SubscriptionAccountInfo, from controller: UIViewController) {
        Indicator.present(account.usageURL, referencedView: controller.view)
    }
}
