import Combine
import Foundation
import KWWKAI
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
    /// In-memory catalogs for on-demand catalog providers (OpenRouter, Cursor, Devin, OpenCode Zen, Fireworks Nexus).
    /// Keyed by lowercased account id. Never written to `.fdmm`.
    private var catalogCache: [String: [ManagedModelFile.Model]] = [:]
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

    /// Opens the provider's sign-in window (browser OAuth or device-code verification). `accountID` is nil to add an
    /// account; somebody whose account is there already gets that one. Throws `SubscriptionError.cancelled` when the
    /// person closed the window or left the page.
    func signIn(
        to provider: SubscriptionProvider,
        region: SubscriptionRegion? = nil,
        accountID: SubscriptionAccountInfo.ID? = nil,
        onDeviceCode: (@Sendable (OAuthLogin.DeviceCode) async -> Void)? = nil,
    ) async throws -> SignedIn {
        let added = OSAllocatedUnfairLock<String?>(initialState: nil)
        let purpose: SubscriptionSignIn.Purpose = if let file = accountID.flatMap(files.account(id:)) {
            .again(accountID: file.objectId, account: file.account)
        } else {
            .newAccount { [files] account in
                let known = files.files.filter { $0.provider == provider.rawValue && Self.isSame($0.account, account, of: provider) }
                if let oldest = known.min(by: { ($0.creation, $0.objectId) < ($1.creation, $1.objectId) }) { return oldest.objectId }
                let file = ManagedModelFile(objectId: UUID().uuidString, provider: provider.rawValue, account: account, models: [])
                files.save(file)
                guard files.account(id: file.objectId) != nil else { throw SubscriptionError.signInFailed("the account cannot be saved") }
                added.withLock { $0 = file.objectId }
                return file.objectId
            }
        }

        let outcome: SubscriptionSignIn.Outcome
        do { outcome = try await signIn.signIn(to: provider, region: region, onDeviceCode: onDeviceCode, purpose) } catch {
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
            // The person may have another address/key by now. The ids of an older ChatGPT sign-in stay: a device that still
            // has one needs them.
            if !outcome.account.email.isEmpty { file.account.email = outcome.account.email }
            if let resolvedRegion = outcome.account.region { file.account.region = resolvedRegion }
            if provider == .openRouter {
                file.account.subject = outcome.account.subject
                file.account.keyHash = outcome.account.keyHash
            } else if case let .success(models) = outcome.models {
                if provider.usesOnDemandCatalog {
                    if file.models.isEmpty { file.models = models }
                } else {
                    file.models = ChatGPTModelList.merging(models, into: file.models)
                }
            }
        }
        signOuts[id.lowercased()] = nil
        if provider.usesOnDemandCatalog { catalogCache[id.lowercased()] = nil }
        update()
        chooseDefaultModel(of: id)
        return SignedIn(accountID: id, isFirst: noteSignIn(to: id, of: provider))
    }

    /// Older ChatGPT sign-ins know the same person by another id, so the address goes first there.
    private nonisolated static func isSame(_ known: ManagedModelFile.Account, _ account: ManagedModelFile.Account, of provider: SubscriptionProvider) -> Bool {
        guard provider == .chatGPT, !known.email.isEmpty, !account.email.isEmpty else { return known.subject == account.subject }
        return known.email.lowercased() == account.email.lowercased()
    }

    /// Connects or updates a pasted-token provider (OpenCode Go, OpenCode Zen, Fireworks Nexus, or legacy Kimi Code)
    /// after verifying the token with the provider. Nothing is saved to `.fdmm` or Keychain if verification fails.
    func connectToken(
        to provider: SubscriptionProvider,
        token: String,
        region: SubscriptionRegion? = nil,
        accountID: SubscriptionAccountInfo.ID? = nil,
    ) async throws -> SignedIn {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw SubscriptionError.signInFailed("empty token") }

        let verified: (account: ManagedModelFile.Account, models: [ManagedModelFile.Model])
        let storeID: String?
        switch provider {
        case .kimiCode:
            let existingRegion = accountID.flatMap { files.account(id: $0)?.account.region.flatMap(SubscriptionRegion.init(rawValue:)) }
            let resolvedRegion = region ?? existingRegion ?? .defaultRegion
            verified = try await sessions.kimiCodeClient.verify(token: trimmed, region: resolvedRegion)
            storeID = nil
        case .openCodeGo:
            verified = try await sessions.openCodeGoClient.verify(token: trimmed)
            storeID = nil
        case .openCodeZen, .fireworksNexus:
            verified = try await KWWKSubscriptionCatalog.verifyToken(for: provider, token: trimmed, client: sessions.kwwkHTTPClient)
            storeID = KWWKSubscriptionCatalog.storeID(for: provider, region: nil)
        default:
            throw SubscriptionError.signInUnavailable
        }

        try Task.checkCancellation()
        var addedID: String?
        let id: String
        if let file = accountID.flatMap(files.account(id:)) {
            id = file.objectId
        } else {
            let known = files.files.filter { $0.provider == provider.rawValue && $0.account.subject == verified.account.subject }
            if let oldest = known.min(by: { ($0.creation, $0.objectId) < ($1.creation, $1.objectId) }) {
                id = oldest.objectId
            } else {
                let file = ManagedModelFile(objectId: UUID().uuidString, provider: provider.rawValue, account: verified.account, models: [])
                files.save(file)
                guard files.account(id: file.objectId) != nil else { throw SubscriptionError.signInFailed("the account cannot be saved") }
                addedID = file.objectId
                id = file.objectId
            }
        }

        do {
            try sessions.adopt(.permanentToken(trimmed, provider: provider, subject: verified.account.subject, storeID: storeID), for: id)
        } catch {
            if let addedID { files.remove(id: addedID) }
            throw error
        }

        guard !files.isRemoved(id: id) else {
            _ = await signOut(accountID: id)
            throw SubscriptionError.signInFailed("the account was removed")
        }
        files.edit(id: id) { file in
            file.account.subject = verified.account.subject
            if !verified.account.email.isEmpty { file.account.email = verified.account.email }
            file.account.region = verified.account.region
            file.account.keyHash = verified.account.keyHash
            if provider.usesOnDemandCatalog {
                if file.models.isEmpty { file.models = verified.models }
            } else {
                file.models = ChatGPTModelList.merging(verified.models, into: file.models)
            }
        }
        signOuts[id.lowercased()] = nil
        if provider.usesOnDemandCatalog { catalogCache[id.lowercased()] = nil }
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

    // MARK: On-Demand Model Catalogs

    /// Returns the in-memory cached catalog for `accountID` with current `.fdmm` selection applied.
    func cachedCatalog(for accountID: SubscriptionAccountInfo.ID) -> [ManagedModelFile.Model]? {
        guard let cached = catalogCache[accountID.lowercased()] else { return nil }
        return applyingCatalogSelection(cached, for: accountID)
    }

    func cachedOpenRouterCatalog(for accountID: SubscriptionAccountInfo.ID) -> [ManagedModelFile.Model]? {
        cachedCatalog(for: accountID)
    }

    /// Loads an on-demand catalog provider's full model list into memory without writing disabled models to `.fdmm`.
    func fetchCatalog(for accountID: SubscriptionAccountInfo.ID, forceRefresh: Bool = false) async throws -> [ManagedModelFile.Model] {
        let key = accountID.lowercased()
        if !forceRefresh, let cached = catalogCache[key] {
            return applyingCatalogSelection(cached, for: accountID)
        }
        let file = files.account(id: accountID)
        let provider = file.flatMap { SubscriptionProvider(rawValue: $0.provider) } ?? .openRouter
        let catalog = try await sessions.modelList(for: accountID, provider: provider, account: file?.account)
        catalogCache[key] = catalog
        return applyingCatalogSelection(catalog, for: accountID)
    }

    func fetchOpenRouterCatalog(accountID: SubscriptionAccountInfo.ID, forceRefresh: Bool = false) async throws -> [ManagedModelFile.Model] {
        try await fetchCatalog(for: accountID, forceRefresh: forceRefresh)
    }

    /// Enables or disables a single on-demand catalog model. Only enabled models are persisted in `.fdmm`; enabling the
    /// first model when FlowDown has no default model chooses it as the default.
    func setCatalogModel(_ model: ManagedModelFile.Model, isOn: Bool, accountID: SubscriptionAccountInfo.ID) {
        files.edit(id: accountID) { file in
            if isOn {
                var enabled = model
                enabled.isEnabled = true
                if let index = file.models.firstIndex(where: { $0.identifier == model.identifier }) {
                    file.models[index] = enabled
                } else {
                    file.models.append(enabled)
                }
            } else {
                file.models.removeAll { $0.identifier == model.identifier }
            }
        }
        if !isOn {
            let removedID = SubscriptionModelID(accountID: accountID, modelIdentifier: model.identifier).id
            if ModelManager.ModelIdentifier.defaultModelForConversation.lowercased() == removedID.lowercased() {
                ModelManager.ModelIdentifier.defaultModelForConversation = ""
            }
        }
        update()
        if isOn { chooseDefaultModel(of: accountID) }
    }

    func setOpenRouterModel(_ model: ManagedModelFile.Model, isOn: Bool, accountID: SubscriptionAccountInfo.ID) {
        setCatalogModel(model, isOn: isOn, accountID: accountID)
    }

    private func applyingCatalogSelection(_ catalog: [ManagedModelFile.Model], for accountID: SubscriptionAccountInfo.ID) -> [ManagedModelFile.Model] {
        let enabled = Set((files.account(id: accountID)?.models ?? []).filter(\.isEnabled).map(\.identifier))
        return catalog.map { model in
            var copy = model
            copy.isEnabled = enabled.contains(model.identifier)
            return copy
        }
    }

    // MARK: Changing

    /// The provider's list as it is now, with the switches as they were. Nothing is asked for an account without a sign-in,
    /// nor for a former ChatGPT sign-in, whose list would replace the one another device got with a new sign-in. On-demand
    /// catalog providers load their catalog when browsing instead of writing hundreds of models into `.fdmm`.
    func refreshModels(of accountID: SubscriptionAccountInfo.ID) async throws {
        guard sessions.state(for: accountID) == .signedIn,
              !sessions.isFormerChatGPTSignIn(for: accountID),
              let file = files.account(id: accountID),
              let provider = SubscriptionProvider(rawValue: file.provider),
              !provider.usesOnDemandCatalog
        else { return }
        let fresh = try await sessions.modelList(for: accountID, provider: provider, account: file.account)
        let hadNone = files.account(id: accountID)?.models.isEmpty == true
        files.edit(id: accountID) { $0.models = ChatGPTModelList.merging(fresh, into: $0.models) }
        // The list that belongs to signing in can come this late.
        if hadNone { chooseDefaultModel(of: accountID) }
    }

    func setModel(_ modelID: SubscriptionAccountInfo.Model.ID, isOn: Bool, accountID: SubscriptionAccountInfo.ID) {
        guard let identifier = SubscriptionModelID(modelID)?.modelIdentifier else { return }
        let isOnDemand = files.account(id: accountID)
            .flatMap { SubscriptionProvider(rawValue: $0.provider) }?.usesOnDemandCatalog == true
        files.edit(id: accountID) { file in
            if isOnDemand, !isOn {
                file.models.removeAll { $0.identifier == identifier }
            } else {
                for index in file.models.indices where file.models[index].identifier == identifier { file.models[index].isEnabled = isOn }
            }
        }
        if isOnDemand, !isOn, ModelManager.ModelIdentifier.defaultModelForConversation.lowercased() == modelID.lowercased() {
            ModelManager.ModelIdentifier.defaultModelForConversation = ""
        }
    }

    /// Signed out here in any case, and shown so at once. False when the provider did not confirm it.
    func signOut(accountID: SubscriptionAccountInfo.ID) async -> Bool {
        let key = accountID.lowercased()
        catalogCache[key] = nil
        if let running = signOuts[key] {
            let previous = await running.value
            guard sessions.state(for: accountID) != .signedOut else { return previous }
        }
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
            let provider = files.account(id: accountID).flatMap { SubscriptionProvider(rawValue: $0.provider) }
                ?? sessions.provider(for: accountID)
            guard let provider else { return nil }
            return sessions.liveAccessProblem(for: accountID, provider: provider)
        }
        SubscriptionAccountStore.eraseCredentials = { [weak self, sessions, signIn] in
            signIn.cancel()
            sessions.removeEverything()
            Task { @MainActor in self?.catalogCache.removeAll() }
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

        let syncQueue = DispatchQueue(label: "wiki.qaq.flow.subscription.appgroup.sync", qos: .utility)
        let syncToAppGroup: () -> Void = { [weak models] in
            guard let models else { return }
            syncQueue.async {
                models.dumpEligibleSubscriptionAccountsToAppGroup()
            }
        }
        files.accounts
            .map { _ in () }
            .merge(with: files.didAdoptLoad)
            .merge(with: files.removals.map { _ in () })
            .merge(with: sessions.states.map { _ in () })
            .sink { syncToAppGroup() }
            .store(in: &cancellables)
        syncToAppGroup()
    }
}
