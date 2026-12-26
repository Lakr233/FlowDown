import Combine
import Foundation
import os
import Storage

/// The accounts as the pages show them: their files, which are the same on every device, together with the sign-ins of this
/// one. Whatever a page changes goes through here.
@MainActor
final class SubscriptionAccountSource {
    struct SignedIn: Equatable {
        let accountID: String
        /// The first sign-in to this provider on this device ever, which is followed by a word on whose plan is used now.
        let isFirst: Bool
    }

    /// Tests have their own.
    static var shared = SubscriptionAccountSource(sessions: .shared, signIn: .shared)

    /// The oldest first.
    let accounts = CurrentValueSubject<[SubscriptionAccountInfo], Never>([])

    private let files = SubscriptionAccountStore.shared
    private let sessions: SubscriptionSessions
    private let signIn: SubscriptionSignIn
    private let defaults: UserDefaults
    /// The provider still has to confirm them, by lowercased account id. For the person they are done.
    private var signOuts: [String: Task<Bool, Never>] = [:]
    private var cancellables: Set<AnyCancellable> = []

    init(sessions: SubscriptionSessions, signIn: SubscriptionSignIn, defaults: UserDefaults = .standard) {
        self.sessions = sessions
        self.signIn = signIn
        self.defaults = defaults
        // Both values are read again on the main thread: what was sent on another one arrives there late.
        for change in [files.accounts.map { _ in () }.eraseToAnyPublisher(), sessions.states.map { _ in () }.eraseToAnyPublisher()] {
            change.ensureMainThread().sink { [weak self] _ in MainActor.assumeIsolated { self?.update() } }.store(in: &cancellables)
        }
    }

    func account(_ id: SubscriptionAccountInfo.ID) -> SubscriptionAccountInfo? {
        accounts.value.first { $0.id.lowercased() == id.lowercased() }
    }

    private func update() {
        let latest = files.accounts.value.compactMap { file in
            SubscriptionAccountInfo(file, state: signOuts[file.objectId.lowercased()] == nil ? sessions.state(for: file.objectId) : .signedOut)
        }
        if accounts.value != latest { accounts.send(latest) }
    }

    // MARK: Signing in

    /// Opens the provider's sign-in window. `accountID` is nil to add an account; somebody whose account is there already
    /// gets that one. Throws `SubscriptionError.cancelled` when the person closed the window or left the page.
    func signIn(to provider: SubscriptionProvider, accountID: SubscriptionAccountInfo.ID? = nil) async throws -> SignedIn {
        let added = OSAllocatedUnfairLock<String?>(initialState: nil)
        let purpose: SubscriptionSignIn.Purpose = if let file = accountID.flatMap(files.account(id:)) {
            .again(accountID: file.objectId, account: file.account)
        } else {
            .newAccount { [files] account in
                let known = files.files.filter { $0.provider == provider.rawValue && $0.account.subject == account.subject }
                if let oldest = known.min(by: { ($0.creation, $0.objectId) < ($1.creation, $1.objectId) }) { return oldest.objectId }
                let file = ManagedModelFile(objectId: UUID().uuidString, provider: provider.rawValue, account: account, models: [])
                files.save(file)
                guard files.account(id: file.objectId) != nil else { throw SubscriptionError.signInFailed("the account cannot be saved") }
                added.withLock { $0 = file.objectId }
                return file.objectId
            }
        }

        let outcome: SubscriptionSignIn.Outcome
        do { outcome = try await signIn.signIn(purpose) } catch {
            // An account nobody is signed in to anywhere.
            if let id = added.withLock({ $0 }) { files.remove(id: id) }
            throw error is CancellationError ? SubscriptionError.cancelled : error
        }
        let id = outcome.accountID
        guard !files.isRemoved(id: id) else {
            _ = await signOut(accountID: id)
            throw SubscriptionError.signInFailed("the account was removed")
        }
        files.edit(id: id) { file in
            // Another device may have an older client, or the person another address by now.
            file.account.clientID = outcome.account.clientID
            if !outcome.account.email.isEmpty { file.account.email = outcome.account.email }
            if case let .success(models) = outcome.models { file.models = ChatGPTModelList.merging(models, into: file.models) }
        }
        signOuts[id.lowercased()] = nil
        update()
        chooseDefaultModel(of: id)
        return SignedIn(accountID: id, isFirst: noteSignIn(to: id, of: provider))
    }

    /// Only for somebody who has no default model at all: one that is not on this device yet is a choice, too.
    private func chooseDefaultModel(of accountID: String) {
        guard ModelManager.ModelIdentifier.defaultModelForConversation.isEmpty,
              let account = files.account(id: accountID), let model = account.models.first(where: \.isEnabled)
        else { return }
        ModelManager.ModelIdentifier.defaultModelForConversation = SubscriptionModelID(accountID: account.objectId, modelIdentifier: model.identifier).id
    }

    /// When each account was signed in to on this device last, by lowercased id.
    private static func signInsKey(of provider: SubscriptionProvider) -> String { "Subscription.SignIns.\(provider.rawValue)" }

    private func noteSignIn(to accountID: String, of provider: SubscriptionProvider) -> Bool {
        let key = Self.signInsKey(of: provider), known = defaults.dictionary(forKey: key) ?? [:]
        defaults.set(known.merging([accountID.lowercased(): Date()]) { $1 }, forKey: key)
        return known.isEmpty
    }

    /// Whether somebody signed in to the account here after `date` and still is.
    func isSignedIn(to accountID: SubscriptionAccountInfo.ID, since date: Date) -> Bool {
        guard let account = account(accountID), account.state == .signedIn,
              let last = defaults.dictionary(forKey: Self.signInsKey(of: account.provider))?[accountID.lowercased()] as? Date
        else { return false }
        return last > date
    }

    // MARK: Changing

    /// The provider's list as it is now, with the switches as they were. Nothing is asked for an account without a sign-in.
    func refreshModels(of accountID: SubscriptionAccountInfo.ID) async throws {
        guard sessions.state(for: accountID) == .signedIn else { return }
        let fresh = try await sessions.modelList(for: accountID)
        let hadNone = files.account(id: accountID)?.models.isEmpty == true
        files.edit(id: accountID) { $0.models = ChatGPTModelList.merging(fresh, into: $0.models) }
        // The list that belongs to signing in can come this late.
        if hadNone { chooseDefaultModel(of: accountID) }
    }

    func setModel(_ modelID: SubscriptionAccountInfo.Model.ID, isOn: Bool, accountID: SubscriptionAccountInfo.ID) {
        guard let identifier = SubscriptionModelID(modelID)?.modelIdentifier else { return }
        files.edit(id: accountID) { file in
            for index in file.models.indices where file.models[index].identifier == identifier { file.models[index].isEnabled = isOn }
        }
    }

    /// Signed out here in any case, and shown so at once. False when the provider did not confirm it.
    func signOut(accountID: SubscriptionAccountInfo.ID) async -> Bool {
        let key = accountID.lowercased()
        if let running = signOuts[key] { return await running.value }
        let signOut = Task { [sessions] in await sessions.signOut(accountID) }
        signOuts[key] = signOut
        update()
        let isConfirmed = await signOut.value
        // Somebody may have signed in again meanwhile.
        if signOuts[key] == signOut { signOuts[key] = nil }
        update()
        return isConfirmed
    }

    /// On every device: `connect(to:)` ends the sign-in on the others. False when the provider did not confirm that this one
    /// is signed out. An account that cannot be removed, from data that is read-only here, stays as it is with its sign-in.
    func remove(accountID: SubscriptionAccountInfo.ID) async -> Bool {
        files.remove(id: accountID)
        guard files.account(id: accountID) == nil else { return true }
        return await signOut(accountID: accountID)
    }

    // MARK: The Rest of the App

    /// Once, before the first files are read and the first request goes out: gives the models of the accounts to `models`, and
    /// ends the sign-ins of accounts that are removed or erased.
    ///
    /// Only `SubscriptionAccountStore.removals` says that an account is gone. One that is missing in the list may only be
    /// away, with iCloud Sync off or in another iCloud account, and keeps its sign-in.
    func connect(to models: ModelManager = .shared) {
        models.subscriptionAccounts = { [files] in files.accounts.value }
        models.subscriptionTokens = sessions
        models.subscriptionStatus = { [files, sessions] accountID in
            let provider = files.account(id: accountID).flatMap { SubscriptionProvider(rawValue: $0.provider) } ?? .chatGPT
            return switch sessions.state(for: accountID) {
            case .signedIn: nil
            case .signedOut: .signInRequired(provider)
            case .expired: .signInExpired(provider)
            }
        }
        SubscriptionAccountStore.eraseCredentials = { [sessions, signIn] in
            signIn.cancel()
            sessions.removeEverything()
        }

        let end: (String) -> Void = { [weak self, weak models] accountID in
            MainActor.assumeIsolated {
                models?.clearDefaultModel(ofSubscriptionAccount: accountID)
                Task { _ = await self?.signOut(accountID: accountID) }
            }
        }
        files.removals.sink(receiveValue: end).store(in: &cancellables)
        files.removedIDs.forEach(end)
        files.accounts.dropFirst().sink { [weak models] _ in models?.checkDefaultModels() }.store(in: &cancellables)
    }
}
