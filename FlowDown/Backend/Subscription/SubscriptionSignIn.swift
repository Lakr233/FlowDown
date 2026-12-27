import Foundation
import KWWKAI
import enum MCP.PKCE
import os
import Storage
import UIKit

/// Signs somebody in to a browser-OAuth or device-code subscription provider: the browser page, loopback callback,
/// polling/device-code verification, token exchange, identity inspection, and initial models.
final class SubscriptionSignIn: @unchecked Sendable {
    static let shared = SubscriptionSignIn(sessions: .shared, presenter: SubscriptionWebPresenter())

    enum Purpose: Sendable {
        /// An account this app does not have yet. `accountID` learns who it is before any token is kept, and says under
        /// which id they are. Saving the account's file there leaves nothing behind that nobody knows of: should the app
        /// end right after, there is an account to sign in to.
        case newAccount(accountID: @Sendable (ManagedModelFile.Account) async throws -> String)
        /// The account of this file again, on this device for the first time or after its sign-in ended.
        case again(accountID: String, account: ManagedModelFile.Account)
    }

    /// The tokens are in the Keychain by now, `SubscriptionSessions` hands them out.
    struct Outcome: Sendable {
        let accountID: String
        let account: ManagedModelFile.Account
        /// A failure here takes nothing away from the sign-in: `SubscriptionSessions.modelList` asks again.
        let models: Result<[ManagedModelFile.Model], any Error>
    }

    typealias KWWKLoginHandler = @Sendable (
        _ storeID: String,
        _ callbacks: OAuthLogin.Callbacks,
        _ kimiIdentity: KimiDeviceIdentity?,
        _ client: any HTTPClient,
    ) async throws -> OAuthCredentials

    static let callbackPath = "/auth/callback"
    static let openRouterCallbackPath = "/callback"
    /// Never opens this app: the browser window closes on its own as soon as it is sent there.
    static let callbackScheme = "flowdown-sign-in"

    private let sessions: SubscriptionSessions
    private let presenter: any SubscriptionSignInPresenting
    private let timeLimit: Duration
    private let notifications: NotificationCenter
    private let kwwkLogin: KWWKLoginHandler
    private let current = OSAllocatedUnfairLock<Task<Outcome, any Error>?>(initialState: nil)
    /// For tests, which take the socket away.
    var didStartListening: (@Sendable (LoopbackCallbackListener) -> Void)?

    init(
        sessions: SubscriptionSessions,
        presenter: any SubscriptionSignInPresenting,
        timeLimit: Duration = .seconds(15 * 60),
        notifications: NotificationCenter = .default,
        kwwkLogin: KWWKLoginHandler? = nil,
    ) {
        self.sessions = sessions
        self.presenter = presenter
        self.timeLimit = timeLimit
        self.notifications = notifications
        self.kwwkLogin = kwwkLogin ?? Self.defaultKWWKLogin
    }

    /// Throws a `SubscriptionError`, or the network's own error. Cancelling the task closes the browser page. One attempt
    /// at a time: a second one ends the first, whose page may have got lost behind other windows.
    func signIn(_ purpose: Purpose) async throws -> Outcome {
        try await signIn(to: .chatGPT, purpose)
    }

    func signIn(
        to provider: SubscriptionProvider,
        region: SubscriptionRegion? = nil,
        onDeviceCode: (@Sendable (OAuthLogin.DeviceCode) async -> Void)? = nil,
        _ purpose: Purpose,
    ) async throws -> Outcome {
        let attempt: Task<Outcome, any Error> = current.withLock { current in
            let previous = current
            previous?.cancel()
            let attempt = Task { [self] in
                _ = await previous?.result
                return try await perform(provider: provider, region: region, onDeviceCode: onDeviceCode, purpose: purpose)
            }
            current = attempt
            return attempt
        }
        return try await withTaskCancellationHandler { try await attempt.value } onCancel: { attempt.cancel() }
    }

    /// Closes the page of a sign-in that is under way. Nothing is kept of it.
    func cancel() { current.withLock { $0 }?.cancel() }

    private func perform(
        provider: SubscriptionProvider,
        region: SubscriptionRegion?,
        onDeviceCode: (@Sendable (OAuthLogin.DeviceCode) async -> Void)?,
        purpose: Purpose,
    ) async throws -> Outcome {
        do {
            switch provider {
            case .chatGPT:
                let (accountID, account) = try await withTimeLimit(timeLimit, orThrow: SubscriptionError.signInTimedOut) { [self] in
                    try await signInAndKeepChatGPT(purpose)
                }
                // Signed in from here on, whatever comes of the list.
                do {
                    return try await Outcome(accountID: accountID, account: account, models: .success(sessions.modelList(for: accountID, provider: .chatGPT, account: account)))
                } catch {
                    Logger.network.errorFile("[Subscription] no model list after signing in: \(error.logCode)")
                    return Outcome(accountID: accountID, account: account, models: .failure(error))
                }
            case .openRouter:
                let (accountID, account) = try await withTimeLimit(timeLimit, orThrow: SubscriptionError.signInTimedOut) { [self] in
                    try await signInAndKeepOpenRouter(purpose)
                }
                // OpenRouter has 400+ models: start with 0 enabled in `.fdmm` and load the full catalog on demand.
                return Outcome(accountID: accountID, account: account, models: .success([]))
            case .openCodeGo, .openCodeZen, .fireworksNexus:
                throw SubscriptionError.signInUnavailable
            default:
                let (accountID, account, storeID, credentials) = try await withTimeLimit(timeLimit, orThrow: SubscriptionError.signInTimedOut) { [self] in
                    try await signInAndKeepKWWK(provider: provider, region: region, onDeviceCode: onDeviceCode, purpose: purpose)
                }
                if provider == .githubCopilot {
                    await KWWKSubscriptionCatalog.enableCopilotModelsIfNeeded(credentials: credentials, client: sessions.kwwkHTTPClient)
                }
                do {
                    let catalog = try await sessions.modelList(for: accountID, provider: provider, account: account)
                    let initial = provider.usesOnDemandCatalog
                        ? KWWKSubscriptionCatalog.initialEnabledModels(for: provider, storeID: storeID, catalog: catalog)
                        : catalog
                    return Outcome(accountID: accountID, account: account, models: .success(initial))
                } catch {
                    Logger.network.errorFile("[Subscription] no model list after signing in to \(provider.rawValue): \(error.logCode)")
                    return Outcome(accountID: accountID, account: account, models: .failure(error))
                }
            }
        } catch {
            let shown = Self.shown(error, provider: provider)
            let detail = if case let SubscriptionError.signInFailed(reason) = shown { ": \(reason)" } else { "" }
            Logger.network.infoFile("[Subscription] sign-in ended: \(shown.logCode)\(detail)")
            throw shown
        }
    }

    private func signInAndKeepKWWK(
        provider: SubscriptionProvider,
        region: SubscriptionRegion?,
        onDeviceCode: (@Sendable (OAuthLogin.DeviceCode) async -> Void)?,
        purpose: Purpose,
    ) async throws -> (String, ManagedModelFile.Account, String, OAuthCredentials) {
        let hostID = try sessions.hostIDForSignIn()
        var existingRegion: SubscriptionRegion?
        var known: ManagedModelFile.Account?
        if case let .again(_, account) = purpose {
            known = account
            existingRegion = account.region.flatMap(SubscriptionRegion.init(rawValue:))
        }
        let resolvedRegion: SubscriptionRegion? = provider.supportsRegionSelection
            ? (region ?? existingRegion ?? .defaultRegion)
            : nil
        guard let storeID = KWWKSubscriptionCatalog.storeID(for: provider, region: resolvedRegion) else {
            throw SubscriptionError.signInUnavailable
        }

        let activeLoopback = OSAllocatedUnfairLock<KWWKLoopbackListener?>(initialState: nil)
        let activeKiro = OSAllocatedUnfairLock<KWWKKiroLoopbackListener?>(initialState: nil)

        let browser = KWWKBrowserPresenter(
            presenter: presenter,
            callbackScheme: Self.callbackScheme,
            notifications: notifications,
            onForeground: {
                if let listener = activeLoopback.withLock({ $0 }) {
                    await listener.rebindAfterForeground()
                }
                if let kiro = activeKiro.withLock({ $0 }) {
                    await kiro.rebindAfterForeground()
                }
            },
        )
        let callbacks = OAuthLogin.Callbacks(
            onDeviceCode: onDeviceCode,
            browser: browser,
            loopback: { host, port, path in
                let listener = KWWKLoopbackListener(host: host, port: port, path: path)
                activeLoopback.withLock { $0 = listener }
                return listener
            },
        )
        let kimiIdentity = provider == .kimiCode ? KWWKSubscriptionCatalog.kimiDeviceIdentity(hostID: hostID) : nil

        let credentials: OAuthCredentials = if provider == .kiro, kwwkLoginIsDefault {
            try await withBackgroundTime { [client = sessions.kwwkHTTPClient] in
                let kiroListener = KWWKKiroLoopbackListener()
                activeKiro.withLock { $0 = kiroListener }
                return try await OAuthLogin.loginKiro(callbacks: callbacks, client: client, listener: kiroListener)
            }
        } else {
            try await withBackgroundTime { [kwwkLogin, client = sessions.kwwkHTTPClient] in
                try await kwwkLogin(storeID, callbacks, kimiIdentity, client)
            }
        }

        var account = await KWWKSubscriptionCatalog.accountIdentity(
            provider: provider,
            storeID: storeID,
            region: resolvedRegion,
            credentials: credentials,
            client: sessions.kwwkHTTPClient,
        )
        if let known, account.email.isEmpty {
            account.email = known.email
        }

        try Task.checkCancellation()
        let accountID = switch purpose {
        case let .newAccount(chooseID): try await chooseID(account)
        case let .again(accountID, _): accountID
        }
        try Task.checkCancellation()
        try sessions.adopt(
            SubscriptionCredential(kwwk: credentials, provider: provider, storeID: storeID, subject: account.subject),
            for: accountID,
        )
        return (accountID, account, storeID, credentials)
    }

    /// True when `kwwkLogin` is the production `defaultKWWKLogin` (so Kiro injects `KWWKKiroLoopbackListener`).
    private var kwwkLoginIsDefault: Bool {
        ObjectIdentifier(kwwkLogin as AnyObject) == ObjectIdentifier(Self.defaultKWWKLogin as AnyObject)
    }

    private static let defaultKWWKLogin: KWWKLoginHandler = { storeID, callbacks, kimiIdentity, client in
        try await OAuthSubscriptions.login(
            providerId: storeID,
            callbacks: callbacks,
            kimiIdentity: kimiIdentity,
            client: client,
        )
    }

    private func signInAndKeepChatGPT(_ purpose: Purpose) async throws -> (String, ManagedModelFile.Account) {
        // Before the person does anything: without a Keychain there is no point in it.
        let hostID = try sessions.hostIDForSignIn()
        var known: ManagedModelFile.Account?
        var hint: String?
        if case let .again(accountID, account) = purpose {
            known = account
            hint = sessions.idTokenHint(for: accountID)
        }

        var grant = try await authorizeChatGPT(clientID: known?.clientID, hostID: hostID, idTokenHint: hint, loginHint: known?.email.nilIfEmpty)
        let redeemed: (ChatGPTOAuthClient.Tokens, ChatGPTIdentityToken)
        do { redeemed = try await redeemChatGPT(grant) } catch let refusal as ChatGPTOAuthClient.Refusal where refusal.code == "invalid_grant" {
            // The code is worth nothing, but the client was given out with it: once more, without a second registration.
            grant = try await authorizeChatGPT(clientID: grant.clientID, hostID: hostID, idTokenHint: hint, loginHint: known?.email.nilIfEmpty)
            redeemed = try await redeemChatGPT(grant)
        }
        let (tokens, identity) = redeemed

        if let known, identity.subject != known.subject { throw SubscriptionError.otherAccount(.chatGPT, email: known.email) }
        guard tokens.scopes?.contains(ChatGPTOAuthClient.planScope) == true else { throw SubscriptionError.notAllowed(.chatGPT) }

        let account = ManagedModelFile.Account(subject: identity.subject, email: identity.email ?? known?.email ?? "", clientID: grant.clientID)
        try Task.checkCancellation()
        let accountID = switch purpose {
        case let .newAccount(chooseID): try await chooseID(account)
        case let .again(accountID, _): accountID
        }
        try Task.checkCancellation()
        try sessions.adopt(SubscriptionCredential(tokens, clientID: grant.clientID, subject: identity.subject), for: accountID)
        return (accountID, account)
    }

    private func signInAndKeepOpenRouter(_ purpose: Purpose) async throws -> (String, ManagedModelFile.Account) {
        // Verify Keychain availability before launching the browser sheet.
        _ = try sessions.hostIDForSignIn()

        let verifier = PKCE.makeVerifier()
        let state = PKCE.makeVerifier(length: 43)
        let listener = LoopbackCallbackListener(path: Self.openRouterCallbackPath, nextPage: URL(string: "\(Self.callbackScheme)://done")!) { url in
            let query = Self.query(of: url)
            if query["code"] != nil { return query["state"] == state }
            // OpenRouter omits `state` when the user denies authorization; accept error callbacks without state or with matching state.
            if query["error"] != nil { return query["state"] == nil || query["state"] == state }
            return false
        }
        defer { listener.stop() }
        let port = try await listener.listen()
        didStartListening?(listener)
        let callbackURL = "http://127.0.0.1:\(port)\(Self.openRouterCallbackPath)"
        let page = try sessions.openRouterClient.authorizationURL(.init(
            callbackURL: callbackURL,
            codeChallenge: PKCE.makeChallenge(from: verifier),
            state: state,
        ))
        let answer = Self.query(of: try await callback(on: listener, showing: page))

        if let error = answer["error"] {
            let lowered = error.lowercased()
            if lowered == "access_denied" { throw SubscriptionError.notAllowed(.openRouter) }
            if ["cancelled", "canceled", "user_cancelled", "user_canceled"].contains(lowered) { throw SubscriptionError.cancelled }
            throw SubscriptionError.signInFailed(ChatGPTOAuthClient.code(error) ?? "error")
        }
        guard answer["state"] == state else { throw SubscriptionError.signInFailed("state") }
        guard let code = answer["code"]?.nilIfEmpty else { throw SubscriptionError.signInFailed("no code") }

        let (exchanged, keyInfo) = try await withBackgroundTime { [client = sessions.openRouterClient] in
            let exchanged = try await client.exchange(code: code, verifier: verifier)
            let info = try await client.fetchKeyInfo(token: exchanged.key)
            return (exchanged, info)
        }

        let account = ManagedModelFile.Account(
            subject: keyInfo.keyHash,
            email: keyInfo.label,
            clientID: "",
            region: nil,
            keyHash: keyInfo.keyHash,
        )
        try Task.checkCancellation()
        let accountID = switch purpose {
        case let .newAccount(chooseID): try await chooseID(account)
        case let .again(accountID, _): accountID
        }
        try Task.checkCancellation()
        try sessions.adopt(.permanentToken(exchanged.key, provider: .openRouter, subject: keyInfo.keyHash), for: accountID)
        return (accountID, account)
    }

    // MARK: Steps

    private struct Grant {
        var code, clientID, redirectURI, verifier, nonce: String
    }

    private func authorizeChatGPT(clientID: String?, hostID: String, idTokenHint: String?, loginHint: String?) async throws -> Grant {
        let state = PKCE.makeVerifier(length: 43), nonce = PKCE.makeVerifier(length: 43), verifier = PKCE.makeVerifier()
        let listener = LoopbackCallbackListener(path: Self.callbackPath, nextPage: URL(string: "\(Self.callbackScheme)://done")!) {
            Self.query(of: $0)["state"] == state
        }
        defer { listener.stop() }
        let port = try await listener.listen()
        didStartListening?(listener)
        let redirectURI = "http://127.0.0.1:\(port)\(Self.callbackPath)"
        let page = try sessions.client.authorizationURL(.init(
            clientID: clientID, hostID: hostID, redirectURI: redirectURI, state: state, nonce: nonce,
            codeChallenge: PKCE.makeChallenge(from: verifier), idTokenHint: idTokenHint, loginHint: loginHint,
        ))
        let answer = Self.query(of: try await callback(on: listener, showing: page))

        if let issuer = answer["iss"], issuer != sessions.client.endpoints.issuer { throw SubscriptionError.signInFailed("issuer") }
        if let error = answer["error"] {
            throw error == "access_denied" ? SubscriptionError.notAllowed(.chatGPT) : .signInFailed(ChatGPTOAuthClient.code(error) ?? "error")
        }
        let issued = answer["client_id"]?.nilIfEmpty
        if let clientID, let issued, issued != clientID { throw SubscriptionError.signInFailed("another client_id") }
        guard let clientID = clientID ?? issued, clientID != ChatGPTOAuthClient.registeringClientID else { throw SubscriptionError.signInFailed("no client_id") }
        guard let code = answer["code"]?.nilIfEmpty else { throw SubscriptionError.signInFailed("no code") }
        return Grant(code: code, clientID: clientID, redirectURI: redirectURI, verifier: verifier, nonce: nonce)
    }

    /// The tokens for the code, and who they belong to.
    private func redeemChatGPT(_ grant: Grant) async throws -> (ChatGPTOAuthClient.Tokens, ChatGPTIdentityToken) {
        try await withBackgroundTime { [client = sessions.client] in
            let tokens = try await client.exchange(code: grant.code, verifier: grant.verifier, redirectURI: grant.redirectURI, clientID: grant.clientID)
            return try await (tokens, Self.identity(in: tokens, of: grant, client: client))
        }
    }

    private static func identity(in tokens: ChatGPTOAuthClient.Tokens, of grant: Grant, client: ChatGPTOAuthClient) async throws -> ChatGPTIdentityToken {
        guard let token = tokens.id else { throw SubscriptionError.signInFailed("no ID token") }
        func verified() async throws -> ChatGPTIdentityToken {
            try await ChatGPTIdentityToken(
                verifying: token, keys: client.signingKeys(), issuer: client.endpoints.issuer,
                clientID: grant.clientID, nonce: grant.nonce, now: tokens.receivedAt,
            )
        }
        do {
            // Signed with a key that is newer than the list: the next one has it.
            do { return try await verified() } catch ChatGPTIdentityToken.Failure.key { return try await verified() }
        } catch let failure as ChatGPTIdentityToken.Failure {
            throw SubscriptionError.signInFailed("ID token: \(failure.rawValue)")
        }
    }

    /// Shows the page and waits for the callback that ends it. Both the page and what listens for it are gone afterwards.
    private func callback(on listener: LoopbackCallbackListener, showing page: URL) async throws -> URL {
        let (returns, returned) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let observer = notifications.addObserver(forName: UIScene.willEnterForegroundNotification, object: nil, queue: nil) { _ in returned.yield() }
        let listening = Task { for await _ in returns { await Self.listenAgain(on: listener) } }
        let sheet = Task { [presenter] in try await presenter.present(page, callbackScheme: Self.callbackScheme) }
        let watching = Task {
            switch await sheet.result {
            case .success: listener.abandon(SubscriptionError.signInFailed("no callback"))
            case let .failure(error): listener.abandon(error)
            }
        }
        defer {
            notifications.removeObserver(observer)
            returned.finish()
            listening.cancel()
        }
        do {
            let callback = try await listener.callback()
            listener.stop()
            // It closes on its own. Should it not, it is closed.
            let closing = Task {
                try await Task.sleep(for: .seconds(2))
                sheet.cancel()
            }
            await watching.value
            closing.cancel()
            return callback
        } catch {
            sheet.cancel()
            await watching.value
            throw error
        }
    }

    /// The app was away and iOS may have taken the socket.
    private static func listenAgain(on listener: LoopbackCallbackListener) async {
        for pause in [Duration.milliseconds(300), .seconds(1), .seconds(3)] {
            do {
                try await listener.listen()
                return
            } catch LoopbackCallbackListener.Failure.cannotListen {
                guard (try? await Task.sleep(for: pause)) != nil else { return }
            } catch { return }
        }
        listener.abandon(SubscriptionError.signInUnavailable)
    }

    /// The parameters of a callback. A plus is a space there, and the first of two with the same name counts.
    private static func query(of url: URL) -> [String: String] {
        var components = URLComponents()
        components.percentEncodedQuery = url.query(percentEncoded: true)?.replacingOccurrences(of: "+", with: "%20")
        return Dictionary((components.queryItems ?? []).compactMap { item in item.value.map { (item.name, $0) } }, uniquingKeysWith: { first, _ in first })
    }

    private static func shown(_ error: any Error, provider: SubscriptionProvider) -> any Error {
        switch error {
        case is SubscriptionError: error
        case is CancellationError, LoopbackCallbackListener.Failure.stopped: SubscriptionError.cancelled
        case is LoopbackCallbackListener.Failure: SubscriptionError.signInUnavailable
        case let error as URLError where error.code == .cancelled: SubscriptionError.cancelled
        case let error as OAuthLoginError:
            switch error {
            case .cancelled: SubscriptionError.cancelled
            case .timedOut: SubscriptionError.signInTimedOut
            case let .denied(reason): SubscriptionError.signInFailed(reason)
            }
        case let error as OAuthError:
            switch error {
            case .transport: SubscriptionError.temporarilyUnavailable(provider)
            case let .invalidResponse(detail), let .refreshFailed(detail): SubscriptionError.signInFailed(detail)
            default: SubscriptionError.signInFailed(error.localizedDescription)
            }
        case let refusal as ChatGPTOAuthClient.Refusal:
            refusal.isTemporary ? SubscriptionError.temporarilyUnavailable(provider) : SubscriptionError.signInFailed(refusal.reason)
        default: error
        }
    }
}
