@testable import FlowDown
import Foundation
import os
import Storage
import Testing
import UIKit

@Suite(.serialized)
struct SubscriptionSignInTests {
    private struct Desk {
        let server = ChatGPTTestServer()
        let store = SubscriptionCredentialMemoryStore()
        let center = NotificationCenter()
        let browser: ChatGPTTestBrowser
        let sessions: SubscriptionSessions
        let signIn: SubscriptionSignIn

        init(timeLimit: Duration = .seconds(30)) {
            let server = server
            browser = ChatGPTTestBrowser { page in try await ChatGPTTestBrowser.visit(server.allow(page)) }
            sessions = SubscriptionSessions(store: store, client: server.client, signOutLimit: .seconds(2), revocationPauses: [.zero, .zero])
            signIn = SubscriptionSignIn(sessions: sessions, presenter: browser, timeLimit: timeLimit, notifications: center)
        }

        func signInFirst(as accountID: String = "ACCOUNT-1") async throws -> SubscriptionSignIn.Outcome {
            try await signIn.signIn(.newAccount { _ in accountID })
        }

        /// The person allows it, and what comes back is changed on the way.
        func answer(changing change: @escaping @Sendable (inout [String: String?]) -> Void) {
            let server = server
            browser.use { page in try await ChatGPTTestBrowser.visit(server.allow(page, changing: change)) }
        }

        /// Nothing is kept, and neither a page nor a listener stays behind.
        func expectNothingLeft(_ location: SourceLocation = #_sourceLocation) async throws {
            #expect(try store.accountIDs().isEmpty, sourceLocation: location)
            try await expectClosed(location)
        }

        func expectClosed(_ location: SourceLocation = #_sourceLocation) async throws {
            #expect(browser.openPages == 0, sourceLocation: location)
            try await Task.sleep(for: .milliseconds(100))
            #expect(await !ChatGPTTestBrowser.isListening(browser.port), sourceLocation: location)
        }
    }

    private static let account = ManagedModelFile.Account(subject: "user-1", email: "a+b@example.com", clientID: "oaiapp_1")

    // MARK: Requests

    @Test(.timeLimit(.minutes(1)))
    func theFirstSignInRegistersAndSendsWhatOpenAIAsksFor() async throws {
        let desk = Desk()
        let asked = OSAllocatedUnfairLock<ManagedModelFile.Account?>(initialState: nil)
        let outcome = try await desk.signIn.signIn(.newAccount { [store = desk.store] account in
            asked.withLock { $0 = account }
            // No token before it is known where it belongs.
            #expect((try? store.accountIDs()) == [])
            return "ACCOUNT-1"
        })

        #expect(outcome.accountID == "ACCOUNT-1" && outcome.account == Self.account && asked.withLock { $0 } == Self.account)
        #expect(try outcome.models.get() == [.init(identifier: "gpt-6.2-sol", name: "GPT-6.2 Sol", capabilities: [.visual, .tool, .developerRole], contextLength: nil)])
        #expect(desk.sessions.state(for: "account-1") == .signedIn)
        try await desk.expectClosed()

        let page = try #require(desk.server.read { $0.authorizeQueries.first })
        #expect(Set(page.keys) == [
            "client_id", "agent_name_hint", "ext_agent_host_id", "response_type", "redirect_uri", "scope", "resource",
            "state", "nonce", "code_challenge_method", "code_challenge",
        ])
        #expect(page["client_id"] == "dynamic_agent_client" && page["agent_name_hint"] == "FlowDown" && page["response_type"] == "code")
        #expect(page["redirect_uri"] == "http://127.0.0.1:\(desk.browser.port)/auth/callback")
        #expect(page["scope"] == "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct")
        #expect(page["resource"] == "https://api.openai.com/v1" && page["code_challenge_method"] == "S256")
        let host = try #require(page["ext_agent_host_id"])
        #expect(host.wholeMatch(of: #/urn:uuid:[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}/#) != nil)
        #expect(try desk.store.hostID() == host)
        #expect((page["state"]?.count ?? 0) >= 43 && (page["nonce"]?.count ?? 0) >= 43 && page["state"] != page["nonce"])
        let address = try #require(desk.browser.pages.first?.absoluteString)
        #expect(address.hasPrefix("https://\(desk.server.host)/authorize?") && address.contains("redirect_uri=http%3A%2F%2F127.0.0.1%3A") && address.contains("resource=https%3A%2F%2Fapi.openai.com%2Fv1"))

        // The server checks the code, the address and PKCE itself.
        let exchange = try #require(desk.server.read { $0.tokenRequests.first })
        #expect(Set(exchange.keys) == ["grant_type", "client_id", "code", "code_verifier", "redirect_uri", "resource"])
        #expect(exchange["grant_type"] == "authorization_code" && exchange["client_id"] == "oaiapp_1" && exchange["redirect_uri"] == page["redirect_uri"])
        #expect((43 ... 128).contains(exchange["code_verifier"]?.count ?? 0))

        let kept = try #require(try desk.store.credential(for: "account-1"))
        #expect(kept.clientID == "oaiapp_1" && kept.subject == "user-1")
        #expect(kept.idToken != nil && kept.tokens?.refresh != nil)
        #expect(kept.tokens?.scopes.contains("chatgpt.tokens.use.direct") == true)
        #expect(desk.server.read { $0.modelTokens } == [kept.tokens?.access])
    }

    @Test(.timeLimit(.minutes(1)))
    func aRepeatedSignInKeepsTheClientAndNamesTheAccount() async throws {
        let desk = Desk()
        _ = try await desk.signInFirst()
        let first = try #require(try desk.store.credential(for: "ACCOUNT-1"))

        let outcome = try await desk.signIn.signIn(.again(accountID: "ACCOUNT-1", account: Self.account))
        #expect(outcome.accountID == "ACCOUNT-1" && outcome.account == Self.account)
        let pages = desk.server.read { $0.authorizeQueries }
        let page = try #require(pages.last)
        #expect(pages.count == 2 && page["client_id"] == "oaiapp_1" && page["agent_name_hint"] == nil)
        #expect(page["id_token_hint"] == first.idToken && page["login_hint"] == "a+b@example.com")
        #expect(desk.browser.pages.last?.absoluteString.contains("login_hint=a%2Bb%40example.com") == true)
        for name in ["state", "nonce", "code_challenge"] { #expect(page[name] != pages[0][name], "\(name) is fresh") }
        #expect(page["ext_agent_host_id"] == pages[0]["ext_agent_host_id"])
        #expect(try desk.store.credential(for: "ACCOUNT-1")?.tokens?.refresh != first.tokens?.refresh)

        // Signed out, the ID token is gone and the client stays.
        #expect(await desk.sessions.signOut("ACCOUNT-1"))
        _ = try await desk.signIn.signIn(.again(accountID: "ACCOUNT-1", account: Self.account))
        let last = try #require(desk.server.read { $0.authorizeQueries.last })
        #expect(last["client_id"] == "oaiapp_1" && last["login_hint"] == "a+b@example.com")
        #expect(last["id_token_hint"] == nil && last["agent_name_hint"] == nil)
        #expect(last["ext_agent_host_id"] == pages[0]["ext_agent_host_id"])
    }

    @Test(.timeLimit(.minutes(1)))
    func aCodeThatIsWorthNothingIsAskedForOnceMoreWithTheSameClient() async throws {
        let desk = Desk()
        desk.server.update { $0.tokenTrouble = [.refusal(status: 400, code: "invalid_grant")] }
        let outcome = try await desk.signInFirst()
        let pages = desk.server.read { $0.authorizeQueries }
        #expect(outcome.account.clientID == "oaiapp_1" && pages.count == 2)
        #expect(pages[1]["client_id"] == "oaiapp_1" && pages[1]["agent_name_hint"] == nil && pages[1]["state"] != pages[0]["state"])

        let stubborn = Desk()
        stubborn.server.update { $0.tokenTrouble = [.refusal(status: 400, code: "invalid_grant"), .refusal(status: 400, code: "invalid_grant")] }
        await #expect(throws: SubscriptionError.signInFailed("invalid_grant")) { try await stubborn.signInFirst() }
        #expect(stubborn.browser.pages.count == 2)
        try await stubborn.expectNothingLeft()
    }

    // MARK: Ways out

    @Test(.timeLimit(.minutes(1)))
    func closingThePageIsNoError() async throws {
        let desk = Desk()
        desk.browser.use { _ in throw SubscriptionError.cancelled }
        await #expect(throws: SubscriptionError.cancelled) { try await desk.signInFirst() }
        #expect(desk.server.read { $0.tokenRequests.isEmpty })
        try await desk.expectNothingLeft()
    }

    @Test(.timeLimit(.minutes(1)))
    func cancellingFromOutsideClosesThePage() async throws {
        let desk = Desk()
        desk.browser.use { _ in try await ChatGPTTestBrowser.wait() }
        let task = Task { try await desk.signInFirst() }
        while desk.browser.openPages == 0 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(await ChatGPTTestBrowser.isListening(desk.browser.port))
        task.cancel()
        await #expect(throws: SubscriptionError.cancelled) { try await task.value }
        try await desk.expectNothingLeft()
    }

    @Test(.timeLimit(.minutes(1)))
    func aSecondSignInEndsTheFirst() async throws {
        let desk = Desk()
        desk.browser.use { _ in try await ChatGPTTestBrowser.wait() }
        let first = Task { try await desk.signInFirst() }
        while desk.browser.openPages == 0 { try await Task.sleep(for: .milliseconds(20)) }
        let server = desk.server
        desk.browser.use { page in try await ChatGPTTestBrowser.visit(server.allow(page)) }
        #expect(try await desk.signInFirst(as: "ACCOUNT-2").accountID == "ACCOUNT-2")
        await #expect(throws: SubscriptionError.cancelled) { try await first.value }
        #expect(try desk.store.accountIDs() == ["account-2"])
        try await desk.expectClosed()
    }

    @Test(.timeLimit(.minutes(1)))
    func timeRunsOut() async throws {
        let desk = Desk(timeLimit: .milliseconds(400))
        desk.browser.use { _ in try await ChatGPTTestBrowser.wait() }
        await #expect(throws: SubscriptionError.signInTimedOut) { try await desk.signInFirst() }
        try await desk.expectNothingLeft()
    }

    @Test(.timeLimit(.minutes(1)))
    func refusingOnThePageIsNotAllowed() async throws {
        let desk = Desk()
        let server = desk.server
        desk.browser.use { page in try await ChatGPTTestBrowser.visit(server.deny(page)) }
        await #expect(throws: SubscriptionError.notAllowed(.chatGPT)) { try await desk.signInFirst() }
        #expect(server.read { $0.tokenRequests.isEmpty })
        try await desk.expectNothingLeft()
    }

    @Test(.timeLimit(.minutes(1)))
    func aPageThatEndsWithoutACallbackIsReported() async throws {
        let desk = Desk()
        desk.browser.use { _ in }
        await #expect(throws: SubscriptionError.signInFailed("no callback")) { try await desk.signInFirst() }
        try await desk.expectNothingLeft()
    }

    @Test(.timeLimit(.minutes(1)))
    func withoutAKeychainThereIsNoPage() async throws {
        let desk = Desk()
        desk.store.refusesWrites = true
        await #expect(throws: SubscriptionError.keychainUnavailable) { try await desk.signInFirst() }
        #expect(desk.browser.pages.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func tokensThatCannotBeKeptAreNotUsed() async throws {
        let desk = Desk()
        let store = desk.store
        await #expect(throws: SubscriptionError.keychainUnavailable) {
            try await desk.signIn.signIn(.newAccount { _ in
                store.refusesWrites = true
                return "ACCOUNT-1"
            })
        }
        #expect(desk.sessions.state(for: "ACCOUNT-1") == .signedOut && desk.server.read { $0.modelTokens.isEmpty })
        try await desk.expectNothingLeft()
    }

    // MARK: Callback

    @Test(.timeLimit(.minutes(1)))
    func aForgedCallbackChangesNothing() async throws {
        let desk = Desk()
        let server = desk.server
        let forged = OSAllocatedUnfairLock<[Int]>(initialState: [])
        desk.browser.use { page in
            let address = ChatGPTTestServer.query(page)["redirect_uri"]!
            for rest in ["?code=forged&state=wrong&client_id=evil", "?code=forged&client_id=evil", "?error=access_denied&state="] {
                let status = try await ChatGPTTestBrowser.visit(URL(string: address + rest)!).status
                forged.withLock { $0.append(status) }
            }
            try await ChatGPTTestBrowser.visit(server.allow(page))
        }
        #expect(try await desk.signInFirst().account.clientID == "oaiapp_1")
        #expect(forged.withLock { $0 } == [400, 400, 400])
        #expect(server.read { $0.tokenRequests.count } == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func aRegistrationNeedsItsClient() async throws {
        let without = Desk()
        without.server.update { $0.issuedClientID = nil }
        await #expect(throws: SubscriptionError.signInFailed("no client_id")) { try await without.signInFirst() }
        #expect(without.server.read { $0.tokenRequests.isEmpty })
        try await without.expectNothingLeft()

        let placeholder = Desk()
        placeholder.server.update { $0.issuedClientID = "dynamic_agent_client" }
        await #expect(throws: SubscriptionError.signInFailed("no client_id")) { try await placeholder.signInFirst() }
        try await placeholder.expectNothingLeft()
    }

    @Test(.timeLimit(.minutes(1)))
    func anotherClientOrIssuerIsRefused() async throws {
        let desk = Desk()
        _ = try await desk.signInFirst()
        let before = try desk.store.credential(for: "ACCOUNT-1")
        desk.answer { $0["client_id"] = "oaiapp_2" }
        await #expect(throws: SubscriptionError.signInFailed("another client_id")) { try await desk.signIn.signIn(.again(accountID: "ACCOUNT-1", account: Self.account)) }
        desk.answer { $0["iss"] = "https://example.com" }
        await #expect(throws: SubscriptionError.signInFailed("issuer")) { try await desk.signIn.signIn(.again(accountID: "ACCOUNT-1", account: Self.account)) }
        #expect(try desk.store.credential(for: "ACCOUNT-1") == before && desk.server.read { $0.tokenRequests.count } == 1)

        // Named again or not at all: both are right.
        desk.answer { $0["client_id"] = "oaiapp_1" }
        _ = try await desk.signIn.signIn(.again(accountID: "ACCOUNT-1", account: Self.account))
        try await desk.expectClosed()
    }

    @Test(.timeLimit(.minutes(1)))
    func whatTheErrorSaysIsNotPassedOnUnlessItIsACode() async throws {
        let desk = Desk()
        desk.answer {
            $0["code"] = nil
            $0["error"] = "server_error"
        }
        await #expect(throws: SubscriptionError.signInFailed("server_error")) { try await desk.signInFirst() }
        desk.answer {
            $0["code"] = nil
            $0["error"] = "a%20b@example.com"
        }
        await #expect(throws: SubscriptionError.signInFailed("error")) { try await desk.signInFirst() }
    }

    // MARK: Who it is

    private static let wrongTokens: [(String, @Sendable (inout ChatGPTTestServer.State) -> Void)] = [
        ("signature", {
            $0.changeHeader = { $0["kid"] = "key-1" }
            $0.signer = .second
        }),
        ("algorithm", { $0.changeHeader = { $0["alg"] = "none" } }),
        ("issuer", { $0.changeClaims = { $0["iss"] = "https://example.com" } }),
        ("audience", { $0.changeClaims = { $0["aud"] = "oaiapp_2" } }),
        ("nonce", { $0.changeClaims = { $0["nonce"] = "other" } }),
        ("expired", { $0.changeClaims = { $0["exp"] = Int(Date.now.timeIntervalSince1970) - 60 } }),
        ("key", { $0.signer = .second }),
    ]

    @Test(.timeLimit(.minutes(1)), arguments: wrongTokens.indices)
    func aWrongIDTokenEndsTheSignIn(_ index: Int) async throws {
        let (name, change) = Self.wrongTokens[index]
        let desk = Desk()
        desk.server.update(change)
        await #expect(throws: SubscriptionError.signInFailed("ID token: \(name)")) { try await desk.signInFirst() }
        #expect(desk.server.read { $0.modelTokens.isEmpty } && desk.sessions.state(for: "ACCOUNT-1") == .signedOut)
        try await desk.expectNothingLeft()
    }

    /// An ID token is as old as OpenAI's clock says, whatever this device shows.
    @Test(.timeLimit(.minutes(1)), arguments: [-86400.0, 86400])
    func aWrongClockOnThisDeviceIsNoReasonToRefuse(offset: TimeInterval) async throws {
        let desk = Desk()
        desk.server.update { $0.clockOffset = offset }
        _ = try await desk.signInFirst()
        // The token itself lasts from now on.
        let left = try #require(try desk.store.credential(for: "ACCOUNT-1")?.tokens?.expiresAt.timeIntervalSinceNow)
        #expect((3500 ... 3600).contains(left))

        let silent = Desk()
        silent.server.update {
            $0.clockOffset = offset
            $0.saysTheTime = false
        }
        await #expect(throws: SubscriptionError.signInFailed("ID token: \(offset < 0 ? "expired" : "issuedLater")")) { try await silent.signInFirst() }
    }

    @Test(.timeLimit(.minutes(1)))
    func aKeyThatIsNewerThanTheListIsLookedUpOnceMore() async throws {
        let desk = Desk()
        desk.server.update {
            $0.signer = .second
            $0.publishedKeys = [[.first], [.first, .second]]
        }
        _ = try await desk.signInFirst()
        #expect(desk.server.read { $0.keyRequests } == 2)
    }

    @Test(.timeLimit(.minutes(1)))
    func somebodyElseDoesNotTakeOverTheAccount() async throws {
        let desk = Desk()
        _ = try await desk.signInFirst()
        let before = try desk.store.credential(for: "ACCOUNT-1")
        desk.server.update { $0.subject = "user-2" }
        await #expect(throws: SubscriptionError.otherAccount(.chatGPT, email: "a+b@example.com")) {
            try await desk.signIn.signIn(.again(accountID: "ACCOUNT-1", account: Self.account))
        }
        #expect(try desk.store.credential(for: "ACCOUNT-1") == before && desk.sessions.state(for: "ACCOUNT-1") == .signedIn)
        try await desk.expectClosed()
    }

    @Test(.timeLimit(.minutes(1)))
    func withoutThePlanNothingIsKept() async throws {
        let desk = Desk()
        desk.server.update { $0.scope = "openid profile email offline_access" }
        await #expect(throws: SubscriptionError.notAllowed(.chatGPT)) { try await desk.signInFirst() }
        #expect(desk.server.read { $0.modelTokens.isEmpty })
        try await desk.expectNothingLeft()
    }

    @Test(.timeLimit(.minutes(1)))
    func anAddressIsNotNeeded_andTheKnownOneStays() async throws {
        let desk = Desk()
        desk.server.update { $0.email = nil }
        #expect(try await desk.signInFirst().account.email.isEmpty)
        #expect(try await desk.signIn.signIn(.again(accountID: "ACCOUNT-1", account: Self.account)).account == Self.account)
    }

    @Test(.timeLimit(.minutes(1)))
    func aMissingModelListTakesNothingAway() async throws {
        let desk = Desk()
        desk.server.update { $0.models = ["data": []] }
        let outcome = try await desk.signInFirst()
        #expect(throws: SubscriptionError.temporarilyUnavailable(.chatGPT)) { try outcome.models.get() }
        #expect(desk.sessions.state(for: "ACCOUNT-1") == .signedIn)
    }

    // MARK: Away and back

    @Test(.timeLimit(.minutes(1)))
    func leavingTheAppAndComingBackKeepsItGoing() async throws {
        let desk = Desk()
        let (server, center) = (desk.server, desk.center)
        let listener = OSAllocatedUnfairLock<LoopbackCallbackListener?>(initialState: nil)
        desk.signIn.didStartListening = { started in listener.withLock { $0 = started } }
        desk.browser.use { page in
            let port = URL(string: ChatGPTTestServer.query(page)["redirect_uri"]!)!.port!
            await listener.withLock { $0 }?.loseSocket()
            #expect(await !ChatGPTTestBrowser.isListening(port))
            // Two scenes come back at the same time.
            for _ in 0 ..< 2 { center.post(name: UIScene.willEnterForegroundNotification, object: nil) }
            for _ in 0 ..< 100 {
                if await ChatGPTTestBrowser.isListening(port) { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            try await ChatGPTTestBrowser.visit(server.allow(page))
        }
        #expect(try await desk.signInFirst().accountID == "ACCOUNT-1")
        listener.withLock { $0 = nil }
        try await desk.expectClosed()
    }

    @Test(.timeLimit(.minutes(1)))
    func aPortThatIsGoneForGoodEndsIt() async throws {
        let desk = Desk()
        let center = desk.center
        let listener = OSAllocatedUnfairLock<LoopbackCallbackListener?>(initialState: nil)
        let holder = OSAllocatedUnfairLock<Int32?>(initialState: nil)
        desk.signIn.didStartListening = { started in listener.withLock { $0 = started } }
        desk.browser.use { page in
            await listener.withLock { $0 }?.loseSocket()
            let port = UInt16(URL(string: ChatGPTTestServer.query(page)["redirect_uri"]!)!.port!)
            holder.withLock { $0 = LoopbackCallbackListenerTests.take(port) }
            center.post(name: UIScene.willEnterForegroundNotification, object: nil)
            try await ChatGPTTestBrowser.wait()
        }
        await #expect(throws: SubscriptionError.signInUnavailable) { try await desk.signInFirst() }
        #expect(desk.browser.openPages == 0)
        let socket = try #require(holder.withLock { $0 })
        close(socket)
    }

    // MARK: Log

    @Test(.timeLimit(.minutes(1)))
    func nothingSecretGetsIntoTheLog() async throws {
        let mark = "subscription-log-\(UUID().uuidString)"
        Logger.network.infoFile(mark)
        let desk = Desk()
        // Other suites write to the same log: whatever must not be in it has a name of its own.
        let email = "mail-secret-1+a@example.com"
        desk.server.update {
            $0.subject = "subject-secret-1"
            $0.email = email
        }
        let account = try await desk.signInFirst().account
        _ = try await desk.signIn.signIn(.again(accountID: "ACCOUNT-1", account: account))
        let idToken = try #require(try desk.store.credential(for: "ACCOUNT-1")?.idToken)
        let used = try await desk.sessions.accessToken(for: "ACCOUNT-1")
        desk.server.update { $0.tokenTrouble = [.network(.timedOut), .refusal(status: 503, code: "busy"), .refusal(status: 400, code: email), .refusal(status: 400, code: "invalid_grant")] }
        for _ in 0 ..< 4 { _ = try? await desk.sessions.accessToken(for: "ACCOUNT-1", replacing: used) }
        desk.server.update { $0.tokenTrouble = [.refusal(status: 400, code: "invalid_request")] }
        _ = try? await desk.signIn.signIn(.again(accountID: "ACCOUNT-1", account: account))
        desk.server.update { $0.subject = "subject-secret-2" }
        _ = try? await desk.signIn.signIn(.again(accountID: "ACCOUNT-1", account: account))
        LogStore.shared.flush()

        let log = String(decoding: LogStore.shared.readRecent(), as: UTF8.self)
        let lines = try #require(log.range(of: mark)).upperBound
        let written = String(log[lines...])
        #expect(written.contains("[Subscription]"))
        let queries = desk.server.read { $0.authorizeQueries }
        let secrets = ["code-secret-", "access-secret-", "refresh-secret-", "subject-secret-", "mail-secret-", idToken, "id_token_hint", "login_hint"] + queries.flatMap { [$0["state"], $0["nonce"], $0["code_challenge"], $0["ext_agent_host_id"]].compactMap(\.self) }
        for secret in secrets { #expect(!written.contains(secret), "\(secret.prefix(12))") }
        // Not by accident either.
        let kept = try #require(try desk.store.credential(for: "ACCOUNT-1"))
        #expect("\(kept) \(String(reflecting: kept))" == "SubscriptionCredential SubscriptionCredential")
    }
}
