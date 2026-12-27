import KWWKAI
import UIKit

/// The same on every page: only a failure says something, closing the window does not.
extension SubscriptionAccountSource {
    /// Nil when it was closed or failed. `isAccountPageNext` leaves the word on whose plan is used to that page.
    @discardableResult
    func signIn(
        to provider: SubscriptionProvider,
        region: SubscriptionRegion? = nil,
        accountID: SubscriptionAccountInfo.ID? = nil,
        isAccountPageNext: Bool = false,
        from controller: UIViewController,
    ) async -> SignedIn? {
        let onDeviceCode: (@Sendable (OAuthLogin.DeviceCode) async -> Void)? = if provider.isDeviceCodeSignIn {
            { [weak controller] deviceCode in
                await Self.handleDeviceCode(deviceCode, provider: provider, on: controller)
            }
        } else {
            nil
        }
        do {
            let result = try await signIn(to: provider, region: region, accountID: accountID, onDeviceCode: onDeviceCode)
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

    @MainActor
    private static func handleDeviceCode(
        _ deviceCode: OAuthLogin.DeviceCode,
        provider: SubscriptionProvider,
        on controller: UIViewController?,
    ) async {
        UIPasteboard.general.string = deviceCode.code
        guard !deviceCode.pageHoldsCode, let controller else { return }
        await withCheckedContinuation { continuation in
            let alert = UIAlertController(
                title: String(localized: "Enter Code on \(provider.title)"),
                message: String(localized: "Code \(deviceCode.code) has been copied to your clipboard. Paste it on the next page to finish signing in."),
                preferredStyle: .alert,
            )
            alert.addAction(UIAlertAction(title: String(localized: "Continue"), style: .default) { _ in
                continuation.resume()
            })
            if !controller.presentOnTop(alert, animated: true) {
                continuation.resume()
            }
        }
    }

    @MainActor
    @discardableResult
    func updateToken(for account: SubscriptionAccountInfo, from controller: UIViewController) async -> Bool {
        await updateToken(accountID: account.id, provider: account.provider, region: account.region, from: controller)
    }

    @MainActor
    @discardableResult
    func updateToken(
        accountID: SubscriptionAccountInfo.ID,
        provider: SubscriptionProvider,
        region: SubscriptionRegion?,
        from controller: UIViewController,
    ) async -> Bool {
        guard provider.isTokenSignIn else { return false }
        guard let token = await Self.promptForToken(provider: provider, on: controller) else { return false }
        do {
            _ = try await connectToken(to: provider, token: token, region: region, accountID: accountID)
            Indicator.present(title: "Signed In", referencingView: controller.view)
            return true
        } catch SubscriptionError.cancelled {
            return false
        } catch is CancellationError {
            return false
        } catch {
            // Wait briefly if the token input alert is still finishing its dismissal animation.
            for _ in 0 ..< 10 where controller.presentedViewController?.isBeingDismissed == true {
                try? await Task.sleep(for: .milliseconds(50))
            }
            controller.topPresentableController?.presentSettingAlert(
                title: "Connection Failed",
                message: "\(error.localizedDescription)",
                allowSimpleDispose: true,
            )
            return false
        }
    }

    @MainActor
    private static func promptForToken(provider: SubscriptionProvider, on controller: UIViewController) async -> String? {
        final class ResumeOnce {
            private var continuation: CheckedContinuation<String?, Never>?
            init(_ continuation: CheckedContinuation<String?, Never>) { self.continuation = continuation }
            func resume(_ value: String?) {
                let pending = continuation
                continuation = nil
                pending?.resume(returning: value)
            }
            deinit {
                continuation?.resume(returning: nil)
            }
        }

        return await withCheckedContinuation { continuation in
            let once = ResumeOnce(continuation)
            let alert = UIAlertController(
                title: String(localized: "Update Token"),
                message: String(localized: "Enter an authorization token for \(provider.title)."),
                preferredStyle: .alert,
            )
            var inputField: UITextField?
            let confirm = UIAlertAction(title: String(localized: "Continue"), style: .default) { _ in
                let trimmed = inputField?.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                once.resume(trimmed.isEmpty ? nil : trimmed)
            }
            confirm.isEnabled = false
            alert.addTextField { textField in
                inputField = textField
                textField.isSecureTextEntry = true
                textField.autocorrectionType = .no
                textField.autocapitalizationType = .none
                textField.spellCheckingType = .no
                textField.smartDashesType = .no
                textField.smartQuotesType = .no
                textField.placeholder = String(localized: "Authorization Token")
                textField.accessibilityLabel = String(localized: "Authorization Token")
                textField.addAction(UIAction { [weak textField, weak confirm] _ in
                    let hasText = !(textField?.text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                    confirm?.isEnabled = hasText
                }, for: .editingChanged)
            }
            alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel) { _ in
                once.resume(nil)
            })
            alert.addAction(confirm)
            alert.preferredAction = confirm
            if !controller.presentOnTop(alert, animated: true) {
                once.resume(nil)
            }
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
        guard !isConfirmed, provider.supportsRemoteRevocation else { return }
        let serviceName = provider == .chatGPT ? "OpenAI" : provider.title
        controller.topPresentableController?.presentSettingAlert(
            title: "Sign Out",
            message: "You're signed out on this device, but \(serviceName) couldn't confirm it. You can also disconnect FlowDown in \(provider.title) settings.",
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
