import Combine
@preconcurrency @testable import FlowDown
import Foundation
import os
@testable import Storage
import Testing

/// The accounts as the app uses them: the files in the data area, the sign-ins of this device, OpenAI's part of signing in
/// and out, and the default model, all together on a device of its own.
@Suite(.serialized, .globalAppState) @MainActor
struct SubscriptionAccountSourceTests {
    typealias ID = ModelManager.ModelIdentifier
    typealias Accounts = SubscriptionAccounts

    @MainActor
    final class Desk {
        let device: SyncedDevice
        let area: any DataArea
        let server: ChatGPTTestServer
        let credentials: SubscriptionCredentialMemoryStore
        let browser: ChatGPTTestBrowser
        let sessions: SubscriptionSessions
        let source: SubscriptionAccountSource

        fileprivate init(
            device: SyncedDevice, area: any DataArea, server: ChatGPTTestServer, credentials: SubscriptionCredentialMemoryStore,
            browser: ChatGPTTestBrowser, sessions: SubscriptionSessions, source: SubscriptionAccountSource,
        ) {
            (self.device, self.area, self.server, self.credentials) = (device, area, server, credentials)
            (self.browser, self.sessions, self.source) = (browser, sessions, source)
        }

        var files: SubscriptionAccountStore { .shared }
        var signedInIDs: Set<String> { (try? credentials.accountIDs()) ?? [] }

        @discardableResult
        func signIn(_ accountID: String? = nil) async throws -> SubscriptionAccountSource.SignedIn {
            try await source.signIn(to: .chatGPT, accountID: accountID)
        }

        /// Signed in with nothing but these models.
        func signIn(having names: [String]) async throws -> String {
            let id = try await signIn().accountID
            files.edit(id: id) { $0.models = SubscriptionAccountSourceTests.models(names) }
            return id
        }

        /// Somebody who signed in before `kwwk` did it.
        func formerAccount(email: String = "a+b@example.com", models: [ManagedModelFile.Model] = []) async throws -> String {
            var file = Accounts.file(email: email)
            (file.account.subject, file.account.clientID, file.models) = ("user-1", "oaiapp_1", models)
            try await ConvTest.runOffMain { [file, area] in try SmallFileStore.save(file, in: area) }
            await SmallFilesCoordinator.shared.reloadNow()
            try sessions.adopt(server.formerCredential(), for: file.objectId)
            return file.objectId
        }

        func person(_ body: @escaping ChatGPTTestBrowser.Person) { browser.use(body) }

        func expectSoon(_ what: Comment, sourceLocation: SourceLocation = #_sourceLocation, _ condition: @MainActor () -> Bool) async {
            try? await ConvTest.waitUntil(timeout: .seconds(20), condition)
            #expect(condition(), what, sourceLocation: sourceLocation)
        }

        /// Nobody is signed in, and no trace of an account is left in the data area.
        func expectNothing(sourceLocation: SourceLocation = #_sourceLocation) async {
            await files.waitForPendingWrites()
            #expect(source.accounts.value.isEmpty && signedInIDs.isEmpty, sourceLocation: sourceLocation)
            #expect(Accounts.names(in: area).isEmpty && ID.defaultModelForConversation == "", sourceLocation: sourceLocation)
        }
    }

    /// The app as `main.swift` starts it, nobody signed in and no model chosen.
    static func with(
        _ label: String, isSynced: Bool = true, signOutLimit: Duration = .seconds(2), _ body: @MainActor (Desk) async throws -> Void,
    ) async throws {
        try await SyncedDevice.with("source-\(label)") { device in
            SyncSettings.setSyncEnabled(isSynced)
            let erase = SubscriptionAccountStore.eraseCredentials
            let (defaults, suite) = try StorageUnitTestSupport.makeDefaults("SignIns")
            defer {
                SubscriptionAccountStore.eraseCredentials = erase
                defaults.removePersistentDomain(forName: suite)
            }
            // Puts the model manager back.
            try await SubscriptionTest.with(accounts: []) { manager in
                ID.defaultModelForConversation = ""
                let server = ChatGPTTestServer(), credentials = SubscriptionCredentialMemoryStore()
                let browser = ChatGPTTestBrowser { page in try await ChatGPTTestBrowser.visit(server.allow(page)) }
                let sessions = SubscriptionSessions(
                    store: credentials, client: server.client, kwwkHTTPClient: server.kwwkClient, kwwkRefreshHTTPClient: server.kwwkClient,
                    signOutLimit: signOutLimit, revocationPauses: [.zero, .zero],
                )
                let signIn = SubscriptionSignIn(
                    sessions: sessions, presenter: browser, timeLimit: .seconds(30), notifications: NotificationCenter(), kwwkLogin: server.login,
                )
                let source = SubscriptionAccountSource(sessions: sessions, signIn: signIn, defaults: defaults)
                source.connect(to: manager)
                let area = try await device.launch()
                try #require(area.kind == (isSynced ? .iCloud : .local))
                try await body(Desk(device: device, area: area, server: server, credentials: credentials, browser: browser, sessions: sessions, source: source))
                withExtendedLifetime(source) {}
            }
        }
    }

    nonisolated static func model(_ accountID: String, _ name: String = "gpt-6.1-sol") -> String { SubscriptionModelID(accountID: accountID, modelIdentifier: name).id }

    nonisolated static func models(_ names: [String]) -> [ManagedModelFile.Model] {
        names.map { .init(identifier: $0, name: $0.uppercased(), capabilities: $0 == "text" ? [.tool, .developerRole] : [.visual, .tool, .developerRole], contextLength: nil) }
    }

    // MARK: Signing In

    @Test(.timeLimit(.minutes(1)))
    func `the first sign-in adds the account with its models and chooses the first one`() async throws {
        let catalogCount = KWWKSubscriptionCatalog.bundledModels(for: .chatGPT, storeID: "openai-codex").count
        try await Self.with("first") { desk in
            var states: [[SubscriptionAccountInfo.State]] = []
            let following = desk.source.accounts.sink { states.append($0.map(\.state)) }
            defer { following.cancel() }
            let result = try await desk.signIn()

            let account = try #require(desk.source.accounts.value.first)
            #expect(result == .init(accountID: account.id, isFirst: true) && desk.source.accounts.value.count == 1)
            #expect(account.email == "a+b@example.com" && account.provider == .chatGPT && account.state == .signedIn && account.problem == nil)
            let model = Self.model(account.id)
            #expect(account.models.count == catalogCount && account.models.first == .init(id: model, name: "GPT-6.1 Sol", capabilities: [.visual, .tool, .developerRole]))
            #expect(ID.defaultModelForConversation == model && ID.availableDefaultModel == model)
            #expect(ModelManager.shared.cloudModel(identifier: model)?.modelDisplayName == "GPT-6.1 Sol")
            #expect(ModelManager.shared.subscriptionProblem(forModel: model) == nil)
            #expect(desk.signedInIDs == [account.id.lowercased()])
            #expect(states.first == [] && states.last == [.signedIn])

            await desk.files.waitForPendingWrites()
            let bytes = try Data(contentsOf: Accounts.url(account.id, in: desk.area))
            let file = try ManagedModelFile.decode(from: bytes)
            #expect(file.account == .init(subject: "workspace-1:user-1", email: "a+b@example.com", clientID: "") && file.models.count == catalogCount)
            for secret in ["access-secret", "refresh-secret", "code-secret"] { #expect(!String(decoding: bytes, as: UTF8.self).contains(secret)) }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func `adding the same account again updates it, and another one gets a row of its own`() async throws {
        try await Self.with("again") { desk in
            let first = try await desk.signIn()
            desk.source.setModel(Self.model(first.accountID), isOn: false, accountID: first.accountID)
            ID.defaultModelForConversation = PrivateCloudComputeCenter.modelIdentifier
            desk.server.update { $0.email = "A+B@example.com" }
            let second = try await desk.signIn()
            #expect(second == .init(accountID: first.accountID, isFirst: false))
            let account = try #require(desk.source.account(first.accountID))
            #expect(desk.source.accounts.value.count == 1 && account.email == "A+B@example.com")
            #expect(account.models.filter { !$0.isOn }.map(\.id) == [Self.model(first.accountID)], "the switches stay as they were")
            #expect(ID.defaultModelForConversation == PrivateCloudComputeCenter.modelIdentifier)

            desk.server.update { ($0.subject, $0.email) = ("user-2", "b@example.com") }
            let other = try await desk.signIn()
            #expect(other.accountID != first.accountID && !other.isFirst)
            #expect(Set(desk.source.accounts.value.map(\.id)) == [first.accountID, other.accountID] && desk.signedInIDs.count == 2)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func `signing in here to an account another device added keeps the account, its client and its model choices`() async throws {
        try await Self.with("elsewhere") { desk in
            var file = Accounts.file(email: "a+b@example.com")
            file.account.subject = "user-1"
            file.models.append(.init(identifier: "gpt-6.1-sol", name: "Old Name", capabilities: [.tool], contextLength: nil, isEnabled: false))
            try await ConvTest.runOffMain { [file, area = desk.area] in try SmallFileStore.save(file, in: area) }
            await SmallFilesCoordinator.shared.reloadNow()
            let account = try #require(desk.source.account(file.objectId))
            #expect(account.state == .notSignedInHere && account.problem == String(localized: "Not Signed In on This Device"))
            #expect(ModelManager.shared.subscriptionProblem(forModel: account.models[0].id) == .signInRequired(.chatGPT))
            #expect(ID.defaultModelForConversation == "", "an account that only arrived chooses nothing")

            let result = try await desk.signIn(file.objectId)
            #expect(result == .init(accountID: file.objectId, isFirst: true), "the first one on this device")
            #expect(desk.source.account(file.objectId)?.state == .signedIn && desk.source.accounts.value.count == 1)
            #expect(desk.files.account(id: file.objectId)?.account == file.account, "a device that still has a former sign-in needs them")
            let models = desk.source.account(file.objectId)?.models ?? []
            #expect(models.first == .init(id: Self.model(file.objectId), name: "GPT-6.1 Sol", capabilities: [.visual, .tool, .developerRole], isOn: false))
            #expect(models.count > 1 && ID.defaultModelForConversation == models[1].id, "a model that is off is not chosen")

            // "Add Model" leads to the same one.
            let signedIn = try await desk.signIn()
            #expect(signedIn.accountID == file.objectId)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func `closing the page, leaving it and saying no leave nothing behind`() async throws {
        try await Self.with("closed") { desk in
            for error in [SubscriptionError.cancelled, CancellationError(), URLError(.cancelled)] as [any Error] {
                desk.person { _ in throw error }
                await #expect(throws: SubscriptionError.cancelled) { try await desk.signIn() }
            }
            desk.person { _ in try await ChatGPTTestBrowser.wait() }
            let leaving = Task { try await desk.signIn() }
            await desk.expectSoon("the page is open") { desk.browser.openPages == 1 }
            leaving.cancel()
            await #expect(throws: SubscriptionError.cancelled) { try await leaving.value }

            desk.person { [server = desk.server] page in try await ChatGPTTestBrowser.visit(server.deny(page)) }
            await #expect(throws: SubscriptionError.cancelled) { try await desk.signIn() }
            await desk.expectNothing()
            #expect(desk.files.removedIDs.isEmpty)

            desk.person { [server = desk.server] page in try await ChatGPTTestBrowser.visit(server.allow(page)) }
            let signedIn = try await desk.signIn()
            #expect(signedIn.isFirst, "none of these was a sign-in")
        }
    }

    /// The file is written before the tokens are kept, so it is there when that fails.
    @Test(.timeLimit(.minutes(1)))
    func `an account whose sign-in cannot be kept goes again, one that was there stays`() async throws {
        try await Self.with("keychain") { desk in
            desk.person { [server = desk.server, credentials = desk.credentials] page in
                credentials.refusesWrites = true
                try await ChatGPTTestBrowser.visit(server.allow(page))
            }
            await #expect(throws: SubscriptionError.keychainUnavailable) { try await desk.signIn() }
            await desk.expectNothing()
            #expect(desk.files.removedIDs.count == 1, "it had been written")

            desk.credentials.refusesWrites = false
            desk.person { [server = desk.server] page in try await ChatGPTTestBrowser.visit(server.allow(page)) }
            let id = try await desk.signIn().accountID
            desk.person { [server = desk.server, credentials = desk.credentials] page in
                credentials.refusesWrites = true
                try await ChatGPTTestBrowser.visit(server.allow(page))
            }
            await #expect(throws: SubscriptionError.keychainUnavailable) { try await desk.signIn() }
            #expect(desk.source.account(id)?.state == .signedIn && desk.source.accounts.value.count == 1)
        }
    }

    /// Nobody knows yet whether every new sign-in has an address.
    @Test(.timeLimit(.minutes(1)))
    func `a new sign-in without an address takes the place of a former one, and the address stays`() async throws {
        try await Self.with("no-address") { desk in
            let id = try await desk.formerAccount()
            desk.server.update { $0.email = nil }
            #expect(try await desk.signIn(id).accountID == id)
            #expect(desk.source.accounts.value.map(\.id) == [id] && desk.source.account(id)?.state == .signedIn)
            #expect(desk.files.account(id: id)?.account.email == "a+b@example.com" && !desk.sessions.isFormerChatGPTSignIn(for: id))
        }
    }

    /// Each device signs in for itself. One that has not yet done so must not bring the former list back, and is not
    /// signed out by the others.
    @Test(.timeLimit(.minutes(1)))
    func `a device with a former sign-in goes on when another one has a new sign-in`() async throws {
        try await Self.with("two-devices") { desk in
            let server = desk.server, id = try await desk.formerAccount(models: Self.models(["old"]))
            let shared = try #require(desk.files.account(id: id)), mine = try desk.credentials.credential(for: id)
            try await desk.source.refreshModels(of: id)
            #expect(desk.source.account(id)?.models.map(\.name) == ["OLD"])

            let theirs = server.formerCredential(clientID: "oaiapp_2"), store = SubscriptionCredentialMemoryStore()
            let other = SubscriptionSessions(
                store: store, client: server.client, kwwkHTTPClient: server.kwwkClient, kwwkRefreshHTTPClient: server.kwwkClient, revocationPauses: [],
            )
            try other.adopt(theirs, for: id)
            let signIn = SubscriptionSignIn(
                sessions: other, presenter: desk.browser, timeLimit: .seconds(30), notifications: NotificationCenter(), kwwkLogin: server.login,
            )
            let outcome = try await signIn.signIn(.again(accountID: id, account: shared.account))
            await desk.expectSoon("the other device's former sign-in is ended") { server.read { !$0.revocations.isEmpty } }
            #expect(server.read { $0.revocations.map { $0["token"] } } == [theirs.tokens?.refresh], "and only that one")

            // Its list arrives here.
            var file = shared
            file.models = try outcome.models.get()
            (file.modified, file.modifiedMs) = (.now.addingTimeInterval(60), Int64(Date.now.timeIntervalSince1970 * 1000) + 60000)
            try await ConvTest.runOffMain { [file, area = desk.area] in try SmallFileStore.save(file, in: area) }
            await SmallFilesCoordinator.shared.reloadNow()
            try #require(desk.files.account(id: id)?.models == file.models)
            try await desk.source.refreshModels(of: id)
            await desk.files.waitForPendingWrites()
            #expect(desk.files.account(id: id)?.models == file.models && desk.files.account(id: id)?.modifiedMs == file.modifiedMs, "nothing is written")

            #expect(desk.source.account(id)?.state == .signedIn && desk.sessions.isFormerChatGPTSignIn(for: id))
            #expect(try desk.credentials.credential(for: id) == mine)
            let renewed = try await desk.sessions.accessToken(for: id, replacing: #require(mine?.tokens?.access))
            #expect(renewed != mine?.tokens?.access && server.read { $0.tokenRequests.last?["client_id"] } == "oaiapp_1")
            #expect(ModelManager.shared.subscriptionProblem(forModel: Self.model(id)) == nil)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func `an account removed on another device while its page is open does not come back`() async throws {
        try await Self.with("removed-meanwhile") { desk in
            let id = try await desk.signIn().accountID
            _ = await desk.source.signOut(accountID: id)
            await desk.files.waitForPendingWrites()
            desk.person { [server = desk.server, area = desk.area] page in
                try Data().write(to: Accounts.markerURL(id, in: area))
                await SmallFilesCoordinator.shared.reloadNow()
                try await ChatGPTTestBrowser.visit(server.allow(page))
            }
            await #expect(throws: SubscriptionError.signInFailed("the account was removed")) { try await desk.signIn(id) }
            #expect(desk.source.accounts.value.isEmpty && desk.signedInIDs.isEmpty)
            #expect(desk.server.read { $0.revocations.count } == 2, "the new sign-in is ended, too")
        }
    }

    // MARK: Models

    @Test(.timeLimit(.minutes(1)))
    func `the switches stay with the account, and a list without news writes nothing`() async throws {
        try await Self.with("switches") { desk in
            let id = try await desk.signIn().accountID
            let models = try #require(desk.files.account(id: id)?.models), second = Self.model(id, models[1].identifier)
            desk.source.setModel(second, isOn: false, accountID: id.lowercased())
            #expect(desk.source.account(id)?.models.filter { !$0.isOn }.map(\.id) == [second])
            #expect(desk.source.account(id)?.listDescription.contains(String(localized: "\(models.count - 1) models")) == true, "only those that are on")
            #expect(ModelManager.shared.subscriptionModels().map(\.model_identifier) == models.map(\.identifier).filter { $0 != models[1].identifier })

            await desk.files.waitForPendingWrites()
            let modified = desk.files.account(id: id)?.modifiedMs
            try await desk.source.refreshModels(of: id)
            #expect(desk.files.account(id: id)?.modifiedMs == modified)

            desk.files.edit(id: id) { $0.models = Array($0.models[1 ... 2]) }
            try await desk.source.refreshModels(of: id)
            #expect(desk.source.account(id)?.models.map(\.name) == models.map(\.name) && desk.source.account(id)?.models.filter { !$0.isOn }.map(\.id) == [second])

            ID.defaultModelForConversation = second
            #expect(ModelManager.shared.cloudModel(identifier: second)?.modelDisplayName == models[1].name, "a chosen model has its name also while it is off")
            _ = await desk.source.signOut(accountID: id)
            #expect(ModelManager.shared.cloudModel(identifier: second)?.modelDisplayName == models[1].name && ID.availableDefaultModel == second)
            desk.files.edit(id: id) { $0.models = Array($0.models[1 ... 2]) }
            try await desk.source.refreshModels(of: id)
            #expect(desk.source.account(id)?.models.count == 2, "nothing is asked for somebody who is signed out")
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func `the chosen model and the sign-in are there after a start`(isSynced: Bool) async throws {
        try await Self.with("start-\(isSynced)", isSynced: isSynced) { desk in
            let id = try await desk.signIn().accountID, model = Self.model(id)
            await desk.files.waitForPendingWrites()
            await desk.device.startAgain {
                ModelManager.shared.checkDefaultModels()
                #expect(ID.defaultModelForConversation == model && ID.availableDefaultModel == "", "not read yet")
                #expect(desk.source.accounts.value.isEmpty)
            }
            await desk.expectSoon("it is read") { desk.source.account(id) != nil }
            ModelManager.shared.checkDefaultModels()
            #expect(ID.defaultModelForConversation == model && ID.availableDefaultModel == model)
            #expect(desk.source.account(id)?.state == .signedIn && desk.signedInIDs == [id.lowercased()])
            #expect(desk.server.read { $0.revocations.isEmpty })
        }
    }

    // MARK: Signing Out, Removing

    @Test(.timeLimit(.minutes(1)))
    func `signing out ends the sign-in at OpenAI and keeps the account and its models`() async throws {
        try await Self.with("sign-out") { desk in
            let id = try await desk.signIn().accountID, model = Self.model(id)
            #expect(await desk.source.signOut(accountID: id))
            let account = try #require(desk.source.account(id))
            #expect(account.state == .notSignedInHere && account.models.count > 1 && desk.signedInIDs.isEmpty)
            #expect(desk.server.read { $0.revocations.count } == 1)
            #expect(ID.defaultModelForConversation == model && ModelManager.shared.subscriptionProblem(forModel: model) == .signInRequired(.chatGPT))
            let again = try await desk.signIn(id)
            #expect(!again.isFirst)
            #expect(desk.source.account(id)?.state == .signedIn)
        }
    }

    /// Only a former sign-in stays on the page of OpenAI until it is ended there, so only it is said to be left.
    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func `a sign-out OpenAI does not answer shows at once and is over here all the same`(isFormer: Bool) async throws {
        try await Self.with("sign-out-hangs-\(isFormer)", signOutLimit: .milliseconds(600)) { desk in
            let id = isFormer ? try await desk.formerAccount() : try await desk.signIn().accountID
            desk.server.update { $0.revokeTrouble = [.hang, .hang] }
            let signOut = Task { await desk.source.signOut(accountID: id) }
            await desk.expectSoon("shown") { desk.source.account(id)?.state == .notSignedInHere }
            #expect(!desk.signedInIDs.isEmpty, "while OpenAI is still asked")
            async let second = desk.source.signOut(accountID: id.uppercased())
            #expect(await (signOut.value, second) == (!isFormer, !isFormer))
            #expect(desk.signedInIDs.isEmpty && desk.source.account(id)?.state == .notSignedInHere)
            #expect(desk.server.read { $0.revocations.count } == 1)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func `removing an account ends its sign-in and takes back the choice of its model`() async throws {
        try await Self.with("remove") { desk in
            let id = try await desk.signIn().accountID
            #expect(await desk.source.remove(accountID: id))
            await desk.files.waitForPendingWrites()
            #expect(desk.source.accounts.value.isEmpty && desk.signedInIDs.isEmpty && ID.defaultModelForConversation == "")
            #expect(Accounts.names(in: desk.area).isEmpty && desk.server.read { $0.revocations.count } == 1)
            let again = try await desk.signIn()
            #expect(!again.isFirst, "the word on whose plan is used comes once")
            #expect(desk.source.accounts.value.count == 1 && desk.source.accounts.value.first?.id != id)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func `an account removed on another device ends the sign-in here`() async throws {
        try await Self.with("remove-elsewhere") { desk in
            let id = try await desk.signIn().accountID
            await desk.files.waitForPendingWrites()
            try await ConvTest.runOffMain { [area = desk.area] in try Data().write(to: Accounts.markerURL(id, in: area)) }
            await SmallFilesCoordinator.shared.reloadNow()
            #expect(desk.source.accounts.value.isEmpty && ID.defaultModelForConversation == "")
            await desk.expectSoon("signed out") { desk.signedInIDs.isEmpty }
            #expect(desk.server.read { $0.revocations.count } == 1)
        }
    }

    /// With another iCloud account, and with a file that is only missing.
    @Test(.timeLimit(.minutes(1)))
    func `an account that is only away keeps its sign-in and its choice`() async throws {
        try await Self.with("away") { desk in
            let id = try await desk.signIn().accountID, model = Self.model(id)
            await desk.files.waitForPendingWrites()
            let url = Accounts.url(id, in: desk.area)
            let bytes = try Data(contentsOf: url)
            try FileManager.default.removeItem(at: url)
            await SmallFilesCoordinator.shared.reloadNow()
            #expect(desk.source.accounts.value.isEmpty && desk.files.hasLoaded && !desk.files.isRemoved(id: id))
            await desk.device.startAgain()
            #expect(desk.source.accounts.value.isEmpty && ID.defaultModelForConversation == model)

            try bytes.write(to: url)
            await SmallFilesCoordinator.shared.reloadNow()
            #expect(desk.source.account(id)?.state == .signedIn && ID.availableDefaultModel == model)
            #expect(desk.signedInIDs == [id.lowercased()] && desk.server.read { $0.revocations.isEmpty })
        }
    }

    /// The removal was read before anybody listened, as when an erase goes on at launch.
    @Test(.timeLimit(.minutes(1)))
    func `a removal that was missed is made up for when the app connects`() async throws {
        try await Self.with("missed") { desk in
            let id = Accounts.file().objectId
            try await ConvTest.runOffMain { [area = desk.area] in
                try FileManager.default.createDirectory(at: Accounts.markerURL(id, in: area).deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data().write(to: Accounts.markerURL(id, in: area))
            }
            await SmallFilesCoordinator.shared.reloadNow()
            try #require(desk.files.removedIDs == [id.lowercased()])
            let tokens = SubscriptionCredential.Tokens(access: "a", refresh: "r", expiresAt: .distantFuture, earliestRefreshAt: nil, scopes: [ChatGPTOAuthClient.planScope])
            try desk.sessions.adopt(SubscriptionCredential(tokens: tokens, idToken: nil, clientID: "client", subject: "s", savedAt: .now), for: id)
            ID.defaultModelForConversation = Self.model(id)
            desk.source.connect()
            #expect(ID.defaultModelForConversation == "")
            await desk.expectSoon("signed out") { desk.signedInIDs.isEmpty }
        }
    }

    /// Every launch finds the markers of all accounts that were ever removed.
    @Test(.timeLimit(.minutes(1)))
    func `a removed account nobody is signed in to here asks nothing of OpenAI and changes nothing`() async throws {
        try await Self.with("nothing-to-end") { desk in
            let id = try await desk.signIn().accountID, model = Self.model(id)
            let removed = (0 ..< 3).map { _ in Accounts.file().objectId }
            try await ConvTest.runOffMain { [area = desk.area] in
                try FileManager.default.createDirectory(at: area.deletedURL, withIntermediateDirectories: true)
                for id in removed { try Data().write(to: Accounts.markerURL(id, in: area)) }
            }
            let asked = desk.server.read { $0.tokenRequests.count }
            let credential = try desk.credentials.credential(for: id)
            await SmallFilesCoordinator.shared.reloadNow()
            try #require(desk.files.removedIDs == Set(removed.map { $0.lowercased() }))
            desk.source.connect()
            // Waits for the ones that are running.
            for id in removed { #expect(await desk.source.signOut(accountID: id)) }

            #expect(desk.server.read { $0.revocations.isEmpty && $0.tokenRequests.count == asked })
            #expect(desk.source.accounts.value.map(\.state) == [.signedIn] && ID.defaultModelForConversation == model)
            #expect(try desk.credentials.credential(for: id) == credential && desk.signedInIDs == [id.lowercased()])
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func `an account that cannot be removed stays, and so does its sign-in`() async throws {
        try await Self.with("read-only") { desk in
            let id = try await desk.signIn().accountID, model = Self.model(id)
            await desk.files.waitForPendingWrites()
            try await ConvTest.runOffMain { [area = desk.area] in
                try Data(#"{"version":99}"#.utf8).write(to: area.formatURL, options: .atomic)
                _ = DataAreaFormat.prepare(area, downloadWait: 0)
            }
            try #require(desk.area.access.isReadOnly)
            #expect(await desk.source.remove(accountID: id))
            #expect(desk.source.account(id)?.state == .signedIn && ID.defaultModelForConversation == model)
            #expect(desk.signedInIDs == [id.lowercased()] && desk.server.read { $0.revocations.isEmpty })
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func `Erase All Data takes the sign-ins and the choice, and one can sign in again`(isSynced: Bool) async throws {
        try await Self.with("erase-\(isSynced)", isSynced: isSynced) { desk in
            let id = try await desk.signIn().accountID
            await desk.files.waitForPendingWrites()
            try await DataMaintenance.eraseAllData()
            await desk.device.settle()
            await desk.expectSoon("all gone") { desk.source.accounts.value.isEmpty && desk.signedInIDs.isEmpty && ID.defaultModelForConversation == "" }
            #expect(ModelManager.shared.cloudModel(identifier: Self.model(id)) == nil)
            try await desk.signIn()
            #expect(desk.source.accounts.value.map(\.state) == [.signedIn] && desk.signedInIDs.count == 1)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func `erasing closes the page of a sign-in that is under way`() async throws {
        try await Self.with("erase-page") { desk in
            desk.person { _ in try await ChatGPTTestBrowser.wait() }
            let signIn = Task { try await desk.signIn() }
            await desk.expectSoon("the page is open") { desk.browser.openPages == 1 }
            try await DataMaintenance.eraseAllData()
            await desk.device.settle()
            await #expect(throws: SubscriptionError.cancelled) { try await signIn.value }
            #expect(desk.browser.openPages == 0)
            await desk.expectNothing()
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func `Reset signs out of everything on this device`() async throws {
        try await Self.with("reset") { desk in
            let id = try await desk.signIn().accountID
            await desk.files.waitForPendingWrites()
            _ = try await desk.device.resetAndStartAgain()
            #expect(desk.signedInIDs.isEmpty && desk.source.accounts.value.isEmpty)
            _ = try await desk.device.setSync(true)
            #expect(desk.source.account(id)?.state == .notSignedInHere, "it is still in iCloud for the other devices")
        }
    }

    // MARK: Told Apart

    @Test(.timeLimit(.minutes(1)))
    func `a sign-in counts from when it was made, on this device and for its account`() async throws {
        try await Self.with("since") { desk in
            let before = Date()
            let id = try await desk.signIn().accountID
            #expect(desk.source.isSignedIn(to: id, since: before) && !desk.source.isSignedIn(to: id, since: Date()))
            #expect(!desk.source.isSignedIn(to: UUID().uuidString, since: before))
            _ = await desk.source.signOut(accountID: id)
            #expect(!desk.source.isSignedIn(to: id, since: before))
        }
    }

    @Test
    func `a row says who it is and how many models are on, or what is wrong`() throws {
        var file = Accounts.file()
        file.models.append(.init(identifier: "off", name: "Off", capabilities: [], contextLength: nil, isEnabled: false))
        let account = try #require(SubscriptionAccountInfo(file, state: .signedIn))
        #expect(account.listDescription == ["someone@example.invalid", String(localized: "1 model")].joinedWithLocalizedComma())
        #expect(account.models.map(\.capabilitiesText) == [[String(localized: "Visual"), String(localized: "Tool")].joinedWithLocalizedComma(), ""])
        #expect(SubscriptionAccountInfo(file, state: .signedOut)?.listDescription == ["someone@example.invalid", String(localized: "Not Signed In on This Device")].joinedWithLocalizedComma())
        #expect(SubscriptionAccountInfo(file, state: .expired)?.problem == String(localized: "Sign-In Expired"))
        #expect(account.matches("gpt test") && account.matches("SOMEONE") && account.matches("chatgpt") && !account.matches("claude"))
        #expect(SubscriptionAccountInfo(Accounts.file(provider: "somebody-new"), state: .signedIn) == nil)
    }
}
