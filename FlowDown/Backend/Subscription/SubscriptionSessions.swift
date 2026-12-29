import Combine
import Foundation
import KWWKAI
import Logger
import os
import Storage
#if !APP_EXTENSION
    import UIKit
#endif

/// The sign-ins of this device: hands out access tokens and `kwwk` credentials, renews and ends them. Account ids are
/// compared without case.
final class SubscriptionSessions: SubscriptionTokenProviding, @unchecked Sendable {
    static let shared: SubscriptionSessions = {
        #if DEBUG
            if DebugSubscriptionServer.hasAnyOverride {
                let chatGPT = DebugChatGPTServer.url.map { ChatGPTOAuthClient(endpoints: DebugChatGPTServer.endpoints(at: $0)) } ?? ChatGPTOAuthClient()
                let openRouter = DebugSubscriptionServer.openRouterURL.map { OpenRouterSubscriptionClient(endpoints: .debug(at: $0)) } ?? OpenRouterSubscriptionClient()
                let kimiCode = DebugSubscriptionServer.kimiCodeURL.map { KimiCodeSubscriptionClient(endpoints: .debug(at: $0)) } ?? KimiCodeSubscriptionClient()
                let openCodeGo = DebugSubscriptionServer.openCodeGoURL.map { OpenCodeGoSubscriptionClient(endpoints: .debug(at: $0)) } ?? OpenCodeGoSubscriptionClient()
                return SubscriptionSessions(
                    store: DebugChatGPTServer.credentials,
                    client: chatGPT,
                    openRouterClient: openRouter,
                    kimiCodeClient: kimiCode,
                    openCodeGoClient: openCodeGo,
                )
            }
        #endif
        return SubscriptionSessions(store: SubscriptionCredentialKeychainStore.shared)
    }()

    static var defaultLockDirectory: URL? {
        #if targetEnvironment(macCatalyst)
            // No other process renews a sign-in there, but the Speech to Text shortcut does so without these sessions.
            return FileManager.default.temporaryDirectory.appendingPathComponent("SubscriptionLocks", isDirectory: true)
        #else
            return AppGroup.sharedSubscriptionLocksURL
        #endif
    }

    enum State: Sendable {
        case signedIn
        /// Also an account that was never signed in to on this device.
        case signedOut
        /// Signed in once, and the provider takes it no longer.
        case expired
    }

    /// By lowercased account id. `state(for:)` also answers for an account that is not in it.
    let states = CurrentValueSubject<[String: State], Never>([:])
    let client: ChatGPTOAuthClient
    let openRouterClient: OpenRouterSubscriptionClient
    let kimiCodeClient: KimiCodeSubscriptionClient
    let openCodeGoClient: OpenCodeGoSubscriptionClient
    let kwwkHTTPClient: any HTTPClient
    let kwwkRefreshHTTPClient: any HTTPClient
    let kwwkRefresherFactory: @Sendable (String, KimiDeviceIdentity?) -> (any OAuthProvider)?

    private struct Shared {
        var states: [String: State] = [:]
        var renewals: [String: Task<SubscriptionCredential, any Error>] = [:]
        /// Renewed, but the Keychain would not take them yet. The tokens before them are used up, so these must not get lost.
        var unsaved: [String: SubscriptionCredential] = [:]
        var signingOut: Set<String> = []
    }

    private let store: any SubscriptionCredentialStoring
    private let signOutLimit: Duration
    private let revocationPauses: [Duration]
    private let lockDirectory: URL?
    private let onStatePersisted: (@Sendable () -> Void)?
    /// Held while the store is read and written, so that a renewal, a sign-in and a sign-out never overwrite each other.
    private let shared = OSAllocatedUnfairLock(initialState: Shared())
    /// Lets the latest states leave last. Recursive: a subscriber may ask for something that changes them again.
    private let publishing = NSRecursiveLock()
    private var unlocking: AnyCancellable?
    private var darwinObserver: FileProviderDarwinNotify.Observer?

    init(
        store: any SubscriptionCredentialStoring,
        client: ChatGPTOAuthClient = .init(),
        openRouterClient: OpenRouterSubscriptionClient = .init(),
        kimiCodeClient: KimiCodeSubscriptionClient = .init(),
        openCodeGoClient: OpenCodeGoSubscriptionClient = .init(),
        kwwkHTTPClient: any HTTPClient = SubscriptionHTTPDefaults.httpClient,
        kwwkRefreshHTTPClient: any HTTPClient = SubscriptionHTTPDefaults.refreshHTTPClient,
        kwwkRefresherFactory: @escaping @Sendable (String, KimiDeviceIdentity?) -> (any OAuthProvider)? = {
            OAuthSubscriptions.refresher(providerId: $0, kimiIdentity: $1)
        },
        signOutLimit: Duration = .seconds(10),
        revocationPauses: [Duration] = [.seconds(1), .seconds(2)],
        lockDirectory: URL? = nil,
        observeDarwinNotifications: Bool? = nil,
        onStatePersisted: (@Sendable () -> Void)? = nil,
    ) {
        let usesSharedKeychain = store is SubscriptionCredentialKeychainStore
        self.store = store
        self.client = client
        self.openRouterClient = openRouterClient
        self.kimiCodeClient = kimiCodeClient
        self.openCodeGoClient = openCodeGoClient
        self.kwwkHTTPClient = kwwkHTTPClient
        self.kwwkRefreshHTTPClient = kwwkRefreshHTTPClient
        self.kwwkRefresherFactory = kwwkRefresherFactory
        self.signOutLimit = signOutLimit
        self.revocationPauses = revocationPauses
        self.lockDirectory = lockDirectory ?? (usesSharedKeychain ? Self.defaultLockDirectory : nil)
        let defaultPersisted: (@Sendable () -> Void)?
        if usesSharedKeychain {
            defaultPersisted = { @Sendable in
                #if !targetEnvironment(macCatalyst)
                    SubscriptionCrossProcessNotify.postStateDidChange()
                #endif
            }
        } else {
            defaultPersisted = nil
        }
        self.onStatePersisted = onStatePersisted ?? defaultPersisted
        reloadStates()
        #if !APP_EXTENSION
            // Started before the first unlock, the Keychain could not be read.
            unlocking = NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)
                .sink { [weak self] _ in self?.reloadStates() }
            #if !targetEnvironment(macCatalyst)
                if observeDarwinNotifications ?? usesSharedKeychain {
                    darwinObserver = SubscriptionCrossProcessNotify.observeStateDidChange { [weak self] in
                        self?.reloadStates()
                    }
                }
            #endif
        #endif
    }

    // MARK: State

    func state(for accountID: String) -> State { shared.withLock { $0.states[Self.key(accountID)] } ?? .signedOut }

    /// Live Keychain status probe for an account, distinguishing a locked device (`errSecInteractionNotAllowed`) from
    /// `.signedOut` or `.expired`.
    func liveAccessProblem(for accountID: String, provider: SubscriptionProvider) -> SubscriptionError? {
        let id = Self.key(accountID)
        do {
            let credential: SubscriptionCredential? = try shared.withLock { state in
                if state.signingOut.contains(id) { return nil }
                if let unsaved = state.unsaved[id] { return unsaved }
                return try store.credential(for: id)
            }
            guard let credential else { return .signInRequired(provider) }
            return credential.tokens == nil ? .signInExpired(credential.resolvedProvider) : nil
        } catch let error as SubscriptionError {
            return error
        } catch {
            return .keychainUnavailable
        }
    }

    func provider(for accountID: String) -> SubscriptionProvider? {
        shared.withLock { state in
            let id = Self.key(accountID)
            return (try? state.unsaved[id] ?? store.credential(for: id))?.resolvedProvider
        }
    }

    func hasKWWKCredentials(for accountID: String) -> Bool {
        shared.withLock { state in
            let id = Self.key(accountID)
            return (try? state.unsaved[id] ?? store.credential(for: id))?.kwwkCredentials != nil
        }
    }

    func isFormerChatGPTSignIn(for accountID: String) -> Bool {
        shared.withLock { state in
            let id = Self.key(accountID)
            return (try? state.unsaved[id] ?? store.credential(for: id))?.isFormerChatGPTSignIn == true
        }
    }

    /// What `kwwk` signs in to `provider`, renews and asks through.
    func namedClient(_ client: any HTTPClient, for provider: SubscriptionProvider) -> any HTTPClient {
        provider == .chatGPT ? ChatGPTHTTPClient(inner: client) : client
    }

    func reloadStates() {
        store.migrateLegacyItemsIfNeeded()
        change { state in
            // What cannot be read now (e.g. device locked before first unlock) stays as it was known.
            guard let ids = try? store.accountIDs() else { return }
            for id in state.states.keys where !ids.contains(id) && !state.signingOut.contains(id) { state.states[id] = .signedOut }
            for id in ids where !state.signingOut.contains(id) {
                guard let credential = try? store.credential(for: id) else { continue }
                state.states[id] = credential.tokens == nil ? .expired : .signedIn
            }
        }
    }

    /// The store and the states change together, and everybody who follows `states` hears of it before this returns.
    private func change<Value>(_ body: (inout Shared) throws -> Value) rethrows -> Value {
        publishing.lock()
        defer { publishing.unlock() }
        let (value, states): (Value, [String: State]?) = try shared.withLockUnchecked {
            let before = $0.states
            let value = try body(&$0)
            return (value, $0.states == before ? nil : $0.states)
        }
        if let states { self.states.send(states) }
        return value
    }

    // MARK: Tokens & Credentials

    func accessToken(for accountID: String) async throws -> String {
        try await accessToken(for: accountID, provider: .chatGPT)
    }

    func accessToken(for accountID: String, provider expectedProvider: SubscriptionProvider) async throws -> String {
        let resolved = try await resolvedCredential(for: accountID, expectedProvider: expectedProvider)
        guard let tokens = resolved.tokens else { throw SubscriptionError.signInExpired(resolved.resolvedProvider) }
        return tokens.access
    }

    func accessToken(for accountID: String, replacing rejected: String) async throws -> String {
        try await accessToken(for: accountID, replacing: rejected, provider: .chatGPT)
    }

    func accessToken(for accountID: String, replacing rejected: String, provider expectedProvider: SubscriptionProvider) async throws -> String {
        let resolved = try await resolvedCredential(for: accountID, replacing: rejected, expectedProvider: expectedProvider)
        guard let tokens = resolved.tokens else { throw SubscriptionError.signInExpired(resolved.resolvedProvider) }
        return tokens.access
    }

    func kwwkCredentials(for accountID: String, provider expectedProvider: SubscriptionProvider) async throws -> OAuthCredentials {
        let resolved = try await resolvedCredential(for: accountID, expectedProvider: expectedProvider)
        if let kwwk = resolved.kwwkCredentials { return kwwk }
        guard let tokens = resolved.tokens else { throw SubscriptionError.signInExpired(resolved.resolvedProvider) }
        return OAuthCredentials(access: tokens.access, refresh: tokens.refresh ?? "", expires: .max, extras: [:])
    }

    func kwwkCredentials(for accountID: String, replacing rejected: String, provider expectedProvider: SubscriptionProvider) async throws -> OAuthCredentials {
        let resolved = try await resolvedCredential(for: accountID, replacing: rejected, expectedProvider: expectedProvider)
        if let kwwk = resolved.kwwkCredentials { return kwwk }
        guard let tokens = resolved.tokens else { throw SubscriptionError.signInExpired(resolved.resolvedProvider) }
        return OAuthCredentials(access: tokens.access, refresh: tokens.refresh ?? "", expires: .max, extras: [:])
    }

    private func resolvedCredential(for accountID: String, expectedProvider: SubscriptionProvider) async throws -> SubscriptionCredential {
        let id = Self.key(accountID)
        let (credential, tokens, provider) = try currentCredential(id, expectedProvider: expectedProvider)
        guard tokens.needsRenewal() else { return credential }
        do {
            return try await renew(id, replacing: tokens.access, expectedProvider: provider)
        } catch {
            let canPass = error is URLError || error as? SubscriptionError == .temporarilyUnavailable(provider)
            guard canPass, .now < tokens.expiresAt else { throw error }
            return credential
        }
    }

    private func resolvedCredential(for accountID: String, replacing rejected: String, expectedProvider: SubscriptionProvider) async throws -> SubscriptionCredential {
        let id = Self.key(accountID)
        let (credential, tokens, provider) = try currentCredential(id, expectedProvider: expectedProvider)
        if tokens.refresh == nil {
            if tokens.access != rejected { return credential }
            return try await endWithCrossProcessLock(id, usedRefresh: nil, usedAccess: rejected, provider: provider)
        }
        if tokens.access != rejected, !tokens.needsRenewal() { return credential }
        return try await renew(id, replacing: rejected, expectedProvider: provider)
    }

    /// The account's models now, in the provider's order.
    func modelList(
        for accountID: String,
        provider: SubscriptionProvider,
        account: ManagedModelFile.Account? = nil,
    ) async throws -> [ManagedModelFile.Model] {
        switch provider {
        case .openRouter:
            let token = try await accessToken(for: accountID, provider: .openRouter)
            do {
                return try await openRouterClient.fetchCatalog(token: token)
            } catch SubscriptionError.signInExpired(.openRouter) {
                _ = try? await accessToken(for: accountID, replacing: token, provider: .openRouter)
                throw SubscriptionError.signInExpired(.openRouter)
            }
        case .openCodeGo:
            let token = try await accessToken(for: accountID, provider: .openCodeGo)
            do {
                return try await openCodeGoClient.fetchModels(token: token)
            } catch SubscriptionError.signInExpired(.openCodeGo) {
                _ = try? await accessToken(for: accountID, replacing: token, provider: .openCodeGo)
                throw SubscriptionError.signInExpired(.openCodeGo)
            }
        case .kimiCode where !hasKWWKCredentials(for: accountID):
            let token = try await accessToken(for: accountID, provider: .kimiCode)
            let region = account?.region.flatMap(SubscriptionRegion.init(rawValue:)) ?? .defaultRegion
            do {
                return try await kimiCodeClient.fetchModels(token: token, region: region)
            } catch SubscriptionError.signInExpired(.kimiCode) {
                _ = try? await accessToken(for: accountID, replacing: token, provider: .kimiCode)
                throw SubscriptionError.signInExpired(.kimiCode)
            }
        default:
            let creds = try await kwwkCredentials(for: accountID, provider: provider)
            let region = account?.region.flatMap(SubscriptionRegion.init(rawValue:))
            let storeID = storedKWWKStoreID(for: accountID)
                ?? KWWKSubscriptionCatalog.storeID(for: provider, region: region)
                ?? provider.rawValue
            return try await KWWKSubscriptionCatalog.fetchModels(
                for: provider,
                storeID: storeID,
                credentials: creds,
                client: kwwkHTTPClient,
            )
        }
    }

    private func storedKWWKStoreID(for accountID: String) -> String? {
        shared.withLock { state in
            let id = Self.key(accountID)
            return (try? state.unsaved[id] ?? store.credential(for: id))?.kwwkStoreID
        }
    }

    private func currentCredential(_ id: String, expectedProvider: SubscriptionProvider = .chatGPT) throws -> (credential: SubscriptionCredential, tokens: SubscriptionCredential.Tokens, provider: SubscriptionProvider) {
        let credential: SubscriptionCredential? = try change { state in
            // Its tokens are about to go: nobody starts a request with them.
            if state.signingOut.contains(id) { return nil }
            if let unsaved = state.unsaved[id] {
                try store.save(unsaved, for: id)
                state.unsaved[id] = nil
            }
            let credential = try store.credential(for: id)
            state.states[id] = credential.map { $0.tokens == nil ? .expired : .signedIn } ?? .signedOut
            return credential
        }
        guard let credential else { throw SubscriptionError.signInRequired(expectedProvider) }
        let provider = credential.resolvedProvider
        guard let tokens = credential.tokens else { throw SubscriptionError.signInExpired(provider) }
        if credential.isFormerChatGPTSignIn {
            guard tokens.scopes.contains(ChatGPTOAuthClient.planScope) else { throw SubscriptionError.notAllowed(.chatGPT) }
        }
        return (credential, tokens, provider)
    }

    /// One renewal at a time for an account. Whoever comes while it runs gets its result, and it goes on when nobody waits any more.
    private func renew(_ id: String, replacing used: String, expectedProvider: SubscriptionProvider) async throws -> SubscriptionCredential {
        let renewal: Task<SubscriptionCredential, any Error> = shared.withLock { state in
            if let running = state.renewals[id] { return running }
            let renewal = Task { [self] in
                defer { shared.withLock { $0.renewals[id] = nil } }
                return try await withBackgroundTime { try await self.performRenewal(id, replacing: used, expectedProvider: expectedProvider) }
            }
            state.renewals[id] = renewal
            return renewal
        }
        return try await renewal.sharedValue
    }

    private func performRenewal(_ id: String, replacing used: String, expectedProvider: SubscriptionProvider) async throws -> SubscriptionCredential {
        try await SubscriptionCrossProcessLock.withAccountLock(accountID: id, directory: lockDirectory) {
            // Double-check against Keychain after acquiring the cross-process lock: another process may have already refreshed.
            let (credential, tokens, provider) = try self.currentCredential(id, expectedProvider: expectedProvider)
            if tokens.access != used, !tokens.needsRenewal() { return credential }
            guard let refresh = tokens.refresh else {
                return try self.endHoldingLock(id, usedRefresh: nil, usedAccess: used, provider: provider)
            }

            let renewed: SubscriptionCredential
            if let kwwkCreds = credential.kwwkCredentials {
                let storeID = credential.kwwkStoreID
                    ?? KWWKSubscriptionCatalog.storeID(for: provider, region: nil)
                    ?? provider.rawValue
                let kimiIdentity: KimiDeviceIdentity? = if provider == .kimiCode {
                    (try? self.hostIDForSignIn()).map(KWWKSubscriptionCatalog.kimiDeviceIdentity(hostID:))
                } else {
                    nil
                }
                guard let refresher = self.kwwkRefresherFactory(storeID, kimiIdentity) else {
                    return try self.endHoldingLock(id, usedRefresh: refresh, usedAccess: used, provider: provider)
                }
                let refreshed: OAuthCredentials
                do {
                    refreshed = try await refresher.refresh(kwwkCreds, using: self.namedClient(self.kwwkRefreshHTTPClient, for: provider))
                } catch let error as OAuthRefreshError {
                    if error.kind == .rejected {
                        return try self.endHoldingLock(id, usedRefresh: refresh, provider: provider)
                    }
                    throw SubscriptionError.temporarilyUnavailable(provider)
                } catch let error as OAuthError {
                    switch error {
                    case .expired:
                        return try self.endHoldingLock(id, usedRefresh: refresh, provider: provider)
                    case .transport:
                        throw SubscriptionError.temporarilyUnavailable(provider)
                    case let .refreshFailed(detail):
                        if detail.contains(" 401") || detail.contains(" 400") || detail.lowercased().contains("invalid_grant") {
                            return try self.endHoldingLock(id, usedRefresh: refresh, provider: provider)
                        }
                        throw SubscriptionError.temporarilyUnavailable(provider)
                    default:
                        throw SubscriptionError.temporarilyUnavailable(provider)
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    throw error is URLError ? error : SubscriptionError.temporarilyUnavailable(provider)
                }
                renewed = credential.renewed(with: refreshed)
            } else {
                let answer: ChatGPTOAuthClient.Tokens
                do { answer = try await self.client.refresh(refresh, clientID: credential.clientID) } catch let refusal as ChatGPTOAuthClient.Refusal {
                    if refusal.endsSignIn { return try self.endHoldingLock(id, usedRefresh: refresh, provider: provider) }
                    throw refusal.isTemporary ? SubscriptionError.temporarilyUnavailable(provider) : .signInFailed(refusal.reason)
                }
                renewed = credential.renewed(with: answer)
            }

            let didPersist: Bool = try self.shared.withLock { state in
                do {
                    // Signed out or signed in again since: these are not the tokens of what is there now.
                    guard try self.store.credential(for: id)?.tokens?.refresh == refresh else { return false }
                    try self.store.save(renewed, for: id)
                    return true
                } catch {
                    state.unsaved[id] = renewed
                    throw error
                }
            }
            if didPersist { self.onStatePersisted?() }
            return try self.currentCredential(id, expectedProvider: provider).credential
        }
    }

    private func endWithCrossProcessLock(
        _ id: String,
        usedRefresh: String?,
        usedAccess: String? = nil,
        provider: SubscriptionProvider,
    ) async throws -> SubscriptionCredential {
        try await SubscriptionCrossProcessLock.withAccountLock(accountID: id, directory: lockDirectory) {
            try self.endHoldingLock(id, usedRefresh: usedRefresh, usedAccess: usedAccess, provider: provider)
        }
    }

    /// The provider takes this token no longer. Another credential may be there by now, else the sign-in is over.
    private func endHoldingLock(_ id: String, usedRefresh: String?, usedAccess: String? = nil, provider: SubscriptionProvider) throws -> SubscriptionCredential {
        let newer: SubscriptionCredential? = try change { state in
            guard var credential = try store.credential(for: id) else { throw SubscriptionError.signInRequired(provider) }
            if let tokens = credential.tokens {
                if let usedRefresh, tokens.refresh != usedRefresh { return credential }
                if let usedAccess, tokens.access != usedAccess { return credential }
            }
            credential.tokens = nil
            credential.kwwkCredentials = nil
            try store.save(credential, for: id)
            state.states[id] = .expired
            return nil
        }
        if let newer { return newer }
        onStatePersisted?()
        Logger.network.infoFile("[Subscription] the sign-in is over")
        throw SubscriptionError.signInExpired(provider)
    }

    // MARK: Signing in and out

    func hostIDForSignIn() throws -> String { try shared.withLock { _ in try store.hostIDForSignIn() } }

    /// Keeps a sign-in that was checked. Whatever was there for this account is replaced.
    func adopt(_ credential: SubscriptionCredential, for accountID: String) throws {
        let id = Self.key(accountID)
        try change { state in
            try store.save(credential, for: id)
            state.unsaved[id] = nil
            state.signingOut.remove(id)
            state.states[id] = .signedIn
        }
        onStatePersisted?()
    }

    /// Keeps a sign-in that takes the place of an older one. A former ChatGPT sign-in is ended at OpenAI then: nothing
    /// waits for that, and nothing comes of it when OpenAI cannot be reached.
    func replace(with credential: SubscriptionCredential, for accountID: String) async throws {
        let id = Self.key(accountID)
        // A renewal that is under way brings the tokens to revoke.
        _ = try? await shared.withLock { $0.renewals[id] }?.sharedValue
        let previous = try await SubscriptionCrossProcessLock.withAccountLock(accountID: id, directory: lockDirectory, proceedOnTimeout: true) {
            let previous = self.shared.withLock { (try? $0.unsaved[id] ?? self.store.credential(for: id)) ?? nil }
            try self.adopt(credential, for: id)
            return previous
        }
        guard let previous, previous.isFormerChatGPTSignIn, previous.tokens?.refresh != nil else { return }
        Task { [self] in await withBackgroundTime { _ = await self.revoke(previous) } }
    }

    /// Ends the sign-in at the provider when supported, then deletes this device's tokens whatever came of it.
    /// `false` when remote revocation was attempted and not confirmed; always `true` for local-only providers, and for the
    /// sign-in ChatGPT shares with Codex, which ends quietly there, too.
    @discardableResult
    func signOut(_ accountID: String) async -> Bool {
        let id = Self.key(accountID)
        // A task of its own: a page that is closed meanwhile must not leave half of it.
        return await Task { [self] in await withBackgroundTime { await self.performSignOut(id) } }.value
    }

    private func performSignOut(_ id: String) async -> Bool {
        let (renewal, provider, isFormer): (Task<SubscriptionCredential, any Error>?, SubscriptionProvider, Bool) = shared.withLock { state in
            state.signingOut.insert(id)
            let existing = try? state.unsaved[id] ?? store.credential(for: id)
            return (state.renewals[id], existing?.resolvedProvider ?? .chatGPT, existing?.isFormerChatGPTSignIn ?? true)
        }
        let isConfirmed: Bool?
        if provider.supportsRemoteRevocation {
            isConfirmed = try? await withTimeLimit(signOutLimit, orThrow: CancellationError()) { [self] () async throws -> Bool in
                // It may be bringing the token that has to be revoked.
                _ = try? await renewal?.sharedValue
                guard let credential = try shared.withLock({ try $0.unsaved[id] ?? store.credential(for: id) }),
                      credential.resolvedProvider.supportsRemoteRevocation
                else { return true }
                return await revoke(credential)
            }
        } else {
            isConfirmed = true
        }
        let didSignOut: Bool = (try? await SubscriptionCrossProcessLock.withAccountLock(
            accountID: id,
            directory: lockDirectory,
            timeout: .seconds(5),
            proceedOnTimeout: true,
        ) {
            self.change { state in
                // Signed in again meanwhile: that one stays.
                guard state.signingOut.remove(id) != nil else { return false }
                state.unsaved[id] = nil
                try? self.store.removeCredential(for: id)
                state.states[id] = .signedOut
                return true
            }
        }) ?? change { state in
            guard state.signingOut.remove(id) != nil else { return false }
            state.unsaved[id] = nil
            try? store.removeCredential(for: id)
            state.states[id] = .signedOut
            return true
        }
        if didSignOut { onStatePersisted?() }
        // Codex says nothing about it either.
        return isConfirmed == true || !isFormer
    }

    private func revoke(_ credential: SubscriptionCredential) async -> Bool {
        guard let refresh = credential.tokens?.refresh else { return true }
        for attempt in 0 ... revocationPauses.count {
            if attempt > 0, (try? await Task.sleep(for: revocationPauses[attempt - 1])) == nil { return false }
            do {
                if credential.isFormerChatGPTSignIn {
                    try await client.revoke(refresh, clientID: credential.clientID)
                } else {
                    try await client.revokeCodex(refresh)
                }
                return true
            } catch let refusal as ChatGPTOAuthClient.Refusal where !refusal.isTemporary {
                return false
            } catch { continue }
        }
        return false
    }

    /// Signs out of every account that is not in `accountIDs`. An account's file can be away for a while (iCloud Sync off,
    /// not downloaded yet): only for a list that is known to be complete.
    func purge(keeping accountIDs: Set<String>) async {
        let kept = Set(accountIDs.map(Self.key))
        for id in ((try? store.accountIDs()) ?? []).subtracting(kept) { await signOut(id) }
    }

    /// For erase and reset: nothing of any sign-in stays on this device. OpenAI is not told.
    func removeEverything() {
        change { state in
            store.removeEverything()
            state.unsaved = [:]
            state.states = [:]
        }
        onStatePersisted?()
    }

    private static func key(_ accountID: String) -> String { accountID.lowercased() }
}
