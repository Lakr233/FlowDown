import Combine
import Foundation
import os
import Storage
import UIKit

/// The sign-ins of this device: hands out access tokens, renews and ends them. Account ids are compared without case.
final class SubscriptionSessions: SubscriptionTokenProviding, @unchecked Sendable {
    static let shared: SubscriptionSessions = {
        #if DEBUG
            if let server = DebugChatGPTServer.url {
                return SubscriptionSessions(store: DebugChatGPTServer.credentials, client: .init(endpoints: DebugChatGPTServer.endpoints(at: server)))
            }
        #endif
        return SubscriptionSessions(store: SubscriptionCredentialKeychainStore.shared)
    }()

    enum State: Sendable {
        case signedIn
        /// Also an account that was never signed in to on this device.
        case signedOut
        /// Signed in once, and OpenAI takes it no longer.
        case expired
    }

    /// By lowercased account id. `state(for:)` also answers for an account that is not in it.
    let states = CurrentValueSubject<[String: State], Never>([:])
    let client: ChatGPTOAuthClient

    private struct Shared {
        var states: [String: State] = [:]
        var renewals: [String: Task<String, any Error>] = [:]
        /// Renewed, but the Keychain would not take them yet. The tokens before them are used up, so these must not get lost.
        var unsaved: [String: SubscriptionCredential] = [:]
        var signingOut: Set<String> = []
    }

    private let store: any SubscriptionCredentialStoring
    private let signOutLimit: Duration
    private let revocationPauses: [Duration]
    /// Held while the store is read and written, so that a renewal, a sign-in and a sign-out never overwrite each other.
    private let shared = OSAllocatedUnfairLock(initialState: Shared())
    /// Lets the latest states leave last. Recursive: a subscriber may ask for something that changes them again.
    private let publishing = NSRecursiveLock()
    private var unlocking: AnyCancellable?

    init(
        store: any SubscriptionCredentialStoring, client: ChatGPTOAuthClient = .init(),
        signOutLimit: Duration = .seconds(10), revocationPauses: [Duration] = [.seconds(1), .seconds(2)],
    ) {
        self.store = store
        self.client = client
        self.signOutLimit = signOutLimit
        self.revocationPauses = revocationPauses
        reloadStates()
        // Started before the first unlock, the Keychain could not be read.
        unlocking = NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)
            .sink { [weak self] _ in self?.reloadStates() }
    }

    // MARK: State

    func state(for accountID: String) -> State { shared.withLock { $0.states[Self.key(accountID)] } ?? .signedOut }

    func reloadStates() {
        change { state in
            // What cannot be read now stays as it was known.
            guard let ids = try? store.accountIDs() else { return }
            for id in state.states.keys where !ids.contains(id) { state.states[id] = .signedOut }
            for id in ids {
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

    // MARK: Tokens

    func accessToken(for accountID: String) async throws -> String {
        let id = Self.key(accountID)
        let tokens = try currentCredential(id).tokens
        guard tokens.needsRenewal() else { return tokens.access }
        do { return try await renew(id, replacing: tokens.access) } catch {
            let canPass = error is URLError || error as? SubscriptionError == .temporarilyUnavailable(.chatGPT)
            guard canPass, .now < tokens.expiresAt else { throw error }
            return tokens.access
        }
    }

    func accessToken(for accountID: String, replacing rejected: String) async throws -> String {
        let id = Self.key(accountID)
        let tokens = try currentCredential(id).tokens
        if tokens.access != rejected, !tokens.needsRenewal() { return tokens.access }
        return try await renew(id, replacing: rejected)
    }

    /// The account's models now, in OpenAI's order and all of them on: `ChatGPTModelList.merging` brings in what was chosen.
    func modelList(for accountID: String) async throws -> [ManagedModelFile.Model] {
        do {
            let token = try await accessToken(for: accountID)
            do { return try await client.models(accessToken: token) } catch let refusal as ChatGPTOAuthClient.Refusal where refusal.status == 401 {
                return try await client.models(accessToken: accessToken(for: accountID, replacing: token))
            }
        } catch let refusal as ChatGPTOAuthClient.Refusal {
            switch refusal.status {
            case 401: throw SubscriptionError.signInExpired(.chatGPT)
            case 403: throw SubscriptionError.notEligible(.chatGPT)
            case _ where refusal.isTemporary: throw SubscriptionError.temporarilyUnavailable(.chatGPT)
            default: throw SubscriptionError.requestRefused(refusal.reason)
            }
        }
    }

    private func currentCredential(_ id: String) throws -> (credential: SubscriptionCredential, tokens: SubscriptionCredential.Tokens) {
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
        guard let credential else { throw SubscriptionError.signInRequired(.chatGPT) }
        guard let tokens = credential.tokens else { throw SubscriptionError.signInExpired(.chatGPT) }
        guard tokens.scopes.contains(ChatGPTOAuthClient.planScope) else { throw SubscriptionError.notAllowed(.chatGPT) }
        return (credential, tokens)
    }

    /// One renewal at a time for an account. Whoever comes while it runs gets its result, and it goes on when nobody waits any more.
    private func renew(_ id: String, replacing used: String) async throws -> String {
        let renewal: Task<String, any Error> = shared.withLock { state in
            if let running = state.renewals[id] { return running }
            let renewal = Task { [self] in
                defer { shared.withLock { $0.renewals[id] = nil } }
                return try await withBackgroundTime { try await self.performRenewal(id, replacing: used) }
            }
            state.renewals[id] = renewal
            return renewal
        }
        return try await renewal.sharedValue
    }

    private func performRenewal(_ id: String, replacing used: String) async throws -> String {
        let (credential, tokens) = try currentCredential(id)
        if tokens.access != used, !tokens.needsRenewal() { return tokens.access }
        guard let refresh = tokens.refresh else { return try end(id, used: nil) }
        let answer: ChatGPTOAuthClient.Tokens
        do { answer = try await client.refresh(refresh, clientID: credential.clientID) } catch let refusal as ChatGPTOAuthClient.Refusal {
            if refusal.endsSignIn { return try end(id, used: refresh) }
            throw refusal.isTemporary ? SubscriptionError.temporarilyUnavailable(.chatGPT) : .signInFailed(refusal.reason)
        }
        let renewed = credential.renewed(with: answer)
        try shared.withLock { state in
            do {
                // Signed out or signed in again since: these are not the tokens of what is there now.
                guard try store.credential(for: id)?.tokens?.refresh == refresh else { return }
                try store.save(renewed, for: id)
            } catch {
                state.unsaved[id] = renewed
                throw error
            }
        }
        return try currentCredential(id).tokens.access
    }

    /// OpenAI takes `used` no longer. Another pair may be there by now, else the sign-in is over.
    private func end(_ id: String, used: String?) throws -> String {
        let newer: String? = try change { state in
            guard var credential = try store.credential(for: id) else { throw SubscriptionError.signInRequired(.chatGPT) }
            if let tokens = credential.tokens, tokens.refresh != used { return tokens.access }
            credential.tokens = nil
            try store.save(credential, for: id)
            state.states[id] = .expired
            return nil
        }
        if let newer { return newer }
        Logger.network.infoFile("[Subscription] the sign-in is over")
        throw SubscriptionError.signInExpired(.chatGPT)
    }

    // MARK: Signing in and out

    func hostIDForSignIn() throws -> String { try shared.withLock { _ in try store.hostIDForSignIn() } }

    /// For `id_token_hint`: who signed in here last. Gone after signing out.
    func idTokenHint(for accountID: String) -> String? { (try? store.credential(for: accountID))?.idToken }

    /// Keeps a sign-in that was checked. Whatever was there for this account is replaced.
    func adopt(_ credential: SubscriptionCredential, for accountID: String) throws {
        let id = Self.key(accountID)
        try change { state in
            try store.save(credential, for: id)
            state.unsaved[id] = nil
            state.signingOut.remove(id)
            state.states[id] = .signedIn
        }
    }

    /// Ends the sign-in at OpenAI, then deletes this device's tokens whatever came of it. `false` when OpenAI did not
    /// confirm it. Also for an account that is removed, here or on another device.
    @discardableResult
    func signOut(_ accountID: String) async -> Bool {
        let id = Self.key(accountID)
        // A task of its own: a page that is closed meanwhile must not leave half of it.
        return await Task { [self] in await withBackgroundTime { await self.performSignOut(id) } }.value
    }

    private func performSignOut(_ id: String) async -> Bool {
        let renewal: Task<String, any Error>? = shared.withLock { state in
            state.signingOut.insert(id)
            return state.renewals[id]
        }
        let isConfirmed = try? await withTimeLimit(signOutLimit, orThrow: CancellationError()) { [self] () async throws -> Bool in
            // It may be bringing the token that has to be revoked.
            _ = try? await renewal?.sharedValue
            guard let credential = try shared.withLock({ try $0.unsaved[id] ?? store.credential(for: id) }), let refresh = credential.tokens?.refresh else { return true }
            return await revoke(refresh, clientID: credential.clientID)
        }
        change { state in
            // Signed in again meanwhile: that one stays.
            guard state.signingOut.remove(id) != nil else { return }
            state.unsaved[id] = nil
            try? store.removeCredential(for: id)
            state.states[id] = .signedOut
        }
        return isConfirmed ?? false
    }

    private func revoke(_ refresh: String, clientID: String) async -> Bool {
        for attempt in 0 ... revocationPauses.count {
            if attempt > 0, (try? await Task.sleep(for: revocationPauses[attempt - 1])) == nil { return false }
            do {
                try await client.revoke(refresh, clientID: clientID)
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
    }

    private static func key(_ accountID: String) -> String { accountID.lowercased() }
}
