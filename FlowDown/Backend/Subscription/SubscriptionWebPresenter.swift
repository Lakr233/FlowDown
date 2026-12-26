import AuthenticationServices
import UIKit

/// Shows the provider's sign-in page. Tests have their own.
protocol SubscriptionSignInPresenting: AnyObject, Sendable {
    /// Returns when the page has gone on to `callbackScheme`, throws `SubscriptionError.cancelled` when the person closed
    /// it. The page is gone in every case, also when the task is cancelled.
    func present(_ page: URL, callbackScheme: String) async throws
}

final class SubscriptionWebPresenter: NSObject, SubscriptionSignInPresenting, ASWebAuthenticationPresentationContextProviding, @unchecked Sendable {
    @MainActor
    func present(_ page: URL, callbackScheme: String) async throws {
        try Task.checkCancellation()
        let ended = OneShotResult<Void>()
        let session = ASWebAuthenticationSession(url: page, callbackURLScheme: callbackScheme) { @Sendable url, error in
            if url != nil {
                ended.finish(.success(()))
            } else {
                let isCancelled = (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin
                ended.finish(.failure(isCancelled ? SubscriptionError.cancelled : .signInUnavailable))
            }
        }
        session.presentationContextProvider = self
        // The browser's own sign-in at the provider may be used.
        session.prefersEphemeralWebBrowserSession = false
        guard session.start() else { throw SubscriptionError.signInUnavailable }
        // iOS does not call the closure above for this, so the wait does not depend on it.
        defer { session.cancel() }
        try await ended.value()
    }

    nonisolated func presentationAnchor(for _: ASWebAuthenticationSession) -> ASPresentationAnchor {
        MainActor.assumeIsolated {
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            let windows = scenes.flatMap(\.windows)
            if let window = windows.first(where: \.isKeyWindow) ?? windows.first { return window }
            return scenes.first.map { ASPresentationAnchor(windowScene: $0) } ?? ASPresentationAnchor()
        }
    }
}
