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
            sessions = SubscriptionSessions(
                store: store, client: server.client, kwwkHTTPClient: server.kwwkClient, kwwkRefreshHTTPClient: server.kwwkClient,
                signOutLimit: .seconds(2), revocationPauses: [.zero, .zero],
            )
            signIn = SubscriptionSignIn(sessions: sessions, presenter: browser, timeLimit: timeLimit, notifications: center, kwwkLogin: server.login)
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

    private static let account = ManagedModelFile.Account(subject: "workspace-1:user-1", email: "a+b@example.com", clientID: "")

    // MARK: Requests

    @Test(.timeLimit(.minutes(1)))
    func theFirstSignInIsTheOneOfCodex() async throws {
        let desk = Desk()
        let asked = OSAllocatedUnfairLock<ManagedModelFile.Account?>(initialState: nil)
        let outcome = try await desk.signIn.signIn(.newAccount { [store = desk.store] account in
            asked.withLock { $0 = account }
            // No token before it is known where it belongs.
            #expect((try? store.accountIDs()) == [])
            return "ACCOUNT-1"
        })

        #expect(outcome.accountID == "ACCOUNT-1" && outcome.account == Self.account && asked.withLock { $0 } == Self.account)
        let models = try outcome.models.get()
        #expect(models.first?.identifier == "gpt-6.1-sol" && models.count == KWWKSubscriptionCatalog.bundledModels(for: .chatGPT, storeID: "openai-codex").count)
        #expect(desk.sessions.state(for: "account-1") == .signedIn && !desk.sessions.isFormerChatGPTSignIn(for: "ACCOUNT-1"))
        try await desk.expectClosed()

        let address = try #require(desk.browser.pages.first)
        #expect(address.absoluteString.hasPrefix("https://auth.openai.com/oauth/authorize?"))
        let page = try #require(desk.server.read { $0.authorizeQueries.first })
        #expect(Set(page.keys) == ["response_type", "client_id", "redirect_uri", "scope", "code_challenge", "code_challenge_method", "state"])
        #expect(page["client_id"] == "app_EMoamEEZ73f0CkXaXp7hrann" && page["scope"] == "openid profile email offline_access")
        #expect(page["redirect_uri"] == "http://localhost:\(desk.browser.port)/auth/callback" && page["code_challenge_method"] == "S256")

        // The server checks the code, the address and PKCE itself. It is told who asks.
        let (exchanges, headers) = desk.server.read { ($0.tokenRequests, $0.tokenHeaders) }
        try #require(exchanges.count == 1)
        #expect(Set(exchanges[0].keys) == ["grant_type", "client_id", "code", "code_verifier", "redirect_uri"])
        #expect(headers.first?["User-Agent"] == ChatGPTHTTPClient.userAgent && headers.first?["originator"] == ChatGPTHTTPClient.originator)

        let kept = try #require(try desk.store.credential(for: "account-1"))
        #expect(kept.kwwkStoreID == "openai-codex" && kept.resolvedProvider == .chatGPT && kept.clientID == "" && kept.subject == "workspace-1:user-1")
    }

    @Test(.timeLimit(.minutes(1)))
    func aRepeatedSignInReplacesTheTokens() async throws {
        let desk = Desk()
        _ = try await desk.signInFirst()
        let first = try #require(try desk.store.credential(for: "ACCOUNT-1"))
        let outcome = try await desk.signIn.signIn(.again(accountID: "ACCOUNT-1", account: Self.account))
        #expect(outcome.accountID == "ACCOUNT-1" && outcome.account == Self.account)
        let pages = desk.server.read { $0.authorizeQueries }
        #expect(pages.count == 2)
        for name in ["state", "code_challenge"] { #expect(pages.last?[name] != pages.first?[name], "\(name) is fresh") }
        #expect(try desk.store.credential(for: "ACCOUNT-1")?.tokens?.refresh != first.tokens?.refresh)
        #expect(desk.server.read { $0.revocations.isEmpty }, "it is the same sign-in, only newer")
    }

    /// Somebody who signed in before `kwwk` did it, whose account and id stay.
    @Test(.timeLimit(.minutes(1)))
    func theNewSignInTakesThePlaceOfAFormerOneAndEndsIt() async throws {
        let desk = Desk()
        let former = desk.server.formerCredential()
        try desk.sessions.adopt(former, for: "ACCOUNT-1")
        #expect(desk.sessions.isFormerChatGPTSignIn(for: "ACCOUNT-1"))
        let known = ManagedModelFile.Account(subject: "user-1", email: "A+B@example.com", clientID: "oaiapp_1")
        _ = try await desk.signIn.signIn(.again(accountID: "ACCOUNT-1", account: known))
        #expect(!desk.sessions.isFormerChatGPTSignIn(for: "ACCOUNT-1") && desk.sessions.state(for: "ACCOUNT-1") == .signedIn)
        #expect(try desk.store.credential(for: "ACCOUNT-1")?.kwwkStoreID == "openai-codex" && desk.store.accountIDs() == ["account-1"])
        for _ in 0 ..< 200 where desk.server.read({ $0.revocations.isEmpty }) { try await Task.sleep(for: .milliseconds(20)) }
        #expect(desk.server.read { $0.revocations } == [["token": former.tokens?.refresh ?? "", "token_type_hint": "refresh_token", "client_id": "oaiapp_1"]])
    }

    @Test(.timeLimit(.minutes(1)))
    func aFormerSignInStaysWhenTheNewOneDoesNotHappen() async throws {
        let desk = Desk()
        let former = desk.server.formerCredential()
        try desk.sessions.adopt(former, for: "ACCOUNT-1")
        let known = ManagedModelFile.Account(subject: "user-1", email: "a+b@example.com", clientID: "oaiapp_1")
        desk.browser.use { _ in throw SubscriptionError.cancelled }
        await #expect(throws: SubscriptionError.cancelled) { try await desk.signIn.signIn(.again(accountID: "ACCOUNT-1", account: known)) }
        let server = desk.server
        desk.browser.use { page in try await ChatGPTTestBrowser.visit(server.allow(page)) }
        desk.server.update { $0.tokenTrouble = [.refusal(status: 500, code: "busy")] }
        await #expect(throws: (any Error).self) { try await desk.signIn.signIn(.again(accountID: "ACCOUNT-1", account: known)) }
        #expect(try desk.store.credential(for: "ACCOUNT-1") == former && desk.server.read { $0.revocations.isEmpty })
        #expect(try await desk.sessions.accessToken(for: "ACCOUNT-1") == former.tokens?.access)
    }

    @Test(.timeLimit(.minutes(1)))
    func aCodeThatIsWorthNothingEndsIt() async throws {
        let desk = Desk()
        desk.server.update { $0.tokenTrouble = [.refusal(status: 400, code: "invalid_grant")] }
        await #expect { try await desk.signInFirst() } throws: { if case SubscriptionError.signInFailed = $0 { true } else { false } }
        #expect(desk.browser.pages.count == 1)
        try await desk.expectNothingLeft()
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

    @Test(.timeLimit(.minutes(1)), arguments: [nil, "The user denied the request."])
    func refusingOnThePageIsNoError(reason: String?) async throws {
        let desk = Desk()
        let server = desk.server
        desk.browser.use { page in try await ChatGPTTestBrowser.visit(server.deny(page, because: reason)) }
        await #expect(throws: SubscriptionError.cancelled) { try await desk.signInFirst() }
        #expect(server.read { $0.tokenRequests.isEmpty })
        try await desk.expectNothingLeft()
    }

    /// `kwwk` takes this for somebody who went back, too.
    @Test(.timeLimit(.minutes(1)))
    func anAccountThatMayNotSignInIsTold() async throws {
        let desk = Desk()
        let server = desk.server
        desk.browser.use { page in try await ChatGPTTestBrowser.visit(server.deny(page, because: "missing_codex_entitlement")) }
        await #expect(throws: SubscriptionError.notAllowed(.chatGPT)) { try await desk.signInFirst() }
        #expect(server.read { $0.tokenRequests.isEmpty })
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
        #expect(desk.sessions.state(for: "ACCOUNT-1") == .signedOut)
        try await desk.expectNothingLeft()
    }

    // MARK: Callback

    @Test(.timeLimit(.minutes(1)))
    func aForgedCallbackSignsNobodyIn() async throws {
        for query in ["?code=forged&state=wrong", "?code=forged"] {
            let desk = Desk()
            desk.browser.use { page in try await ChatGPTTestBrowser.visit(URL(string: ChatGPTTestServer.query(page)["redirect_uri"]! + query)!) }
            await #expect(throws: SubscriptionError.signInFailed("codex OAuth state mismatch")) { try await desk.signInFirst() }
            #expect(desk.server.read { $0.tokenRequests.isEmpty })
            try await desk.expectNothingLeft()
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func aPageThatFailsSaysWhy() async throws {
        let desk = Desk()
        desk.answer {
            $0["code"] = nil
            $0["error"] = "server_error"
        }
        await #expect(throws: SubscriptionError.signInFailed("codex server_error")) { try await desk.signInFirst() }
        #expect(desk.server.read { $0.tokenRequests.isEmpty })
        try await desk.expectNothingLeft()
    }

    // MARK: Who it is

    /// By the address: the same person has another id in the new sign-in.
    @Test(.timeLimit(.minutes(1)))
    func somebodyElseDoesNotTakeOverTheAccount() async throws {
        let desk = Desk()
        let former = desk.server.formerCredential()
        try desk.sessions.adopt(former, for: "ACCOUNT-1")
        desk.server.update { $0.email = "b@example.com" }
        let known = ManagedModelFile.Account(subject: "user-1", email: "a+b@example.com", clientID: "oaiapp_1")
        await #expect(throws: SubscriptionError.otherAccount(.chatGPT, email: "a+b@example.com")) {
            try await desk.signIn.signIn(.again(accountID: "ACCOUNT-1", account: known))
        }
        #expect(try desk.store.credential(for: "ACCOUNT-1") == former && desk.sessions.state(for: "ACCOUNT-1") == .signedIn)
        try await desk.expectClosed()
    }

    @Test(.timeLimit(.minutes(1)))
    func aNewSignInWithoutAnAddressIsNotSomebodyElse() async throws {
        let desk = Desk()
        try desk.sessions.adopt(desk.server.formerCredential(), for: "ACCOUNT-1")
        desk.server.update { $0.email = nil }
        let known = ManagedModelFile.Account(subject: "user-1", email: "a+b@example.com", clientID: "oaiapp_1")
        let account = try await desk.signIn.signIn(.again(accountID: "ACCOUNT-1", account: known)).account
        #expect(account.email == "a+b@example.com" && !desk.sessions.isFormerChatGPTSignIn(for: "ACCOUNT-1"))
        #expect(desk.sessions.state(for: "ACCOUNT-1") == .signedIn)
    }

    @Test(.timeLimit(.minutes(1)))
    func anAddressIsNotNeededWhenNoneIsKnown() async throws {
        let desk = Desk()
        desk.server.update { $0.email = nil }
        let account = try await desk.signInFirst().account
        #expect(account.email.isEmpty && account.subject == "workspace-1:user-1")
        desk.server.update { $0.email = "a+b@example.com" }
        #expect(try await desk.signIn.signIn(.again(accountID: "ACCOUNT-1", account: account)).account.email == "a+b@example.com")
    }

    // MARK: Away and back

    @Test(.timeLimit(.minutes(1)))
    func leavingTheAppAndComingBackKeepsItGoing() async throws {
        let desk = Desk()
        let (server, center) = (desk.server, desk.center)
        desk.browser.use { page in
            // Two scenes come back at the same time. Each opens the port anew.
            for _ in 0 ..< 2 { await MainActor.run { center.post(name: UIScene.willEnterForegroundNotification, object: nil) } }
            try await Task.sleep(for: .milliseconds(500))
            try await ChatGPTTestBrowser.visit(server.allow(page))
        }
        #expect(try await desk.signInFirst().accountID == "ACCOUNT-1")
        try await desk.expectClosed()
    }

    // MARK: Log

    /// What is written to the log from now on.
    static func followLog() -> () throws -> String {
        let mark = "subscription-log-\(UUID().uuidString)"
        Logger.network.infoFile(mark)
        return {
            LogStore.shared.flush()
            let log = String(decoding: LogStore.shared.readRecent(), as: UTF8.self)
            return try String(log[#require(log.range(of: mark)).upperBound...])
        }
    }

    private static let secret = "answer-secret-1.\(String(repeating: "x", count: 60))"

    /// `kwwk` has all of an answer in its error, and one that cannot be read may have the tokens in it.
    private static let answers: [(status: Int, body: String, error: SubscriptionError)] = [
        (200, #"{"access_token":"\#(secret)","refresh_token":"\#(secret)","expires_in":"soon"}"#, .signInFailed("could not decode OAuth token response")),
        (200, secret, .signInFailed("could not decode OAuth token response")),
        (400, #"{"error":"invalid_request","error_description":"\#(secret)"}"#, .signInFailed("HTTP 400 invalid_request")),
        (401, #"{"error":{"code":"\#(secret)","message":"\#(secret)"}}"#, .signInFailed("HTTP 401")),
        (403, "<html>\(secret)</html>", .signInFailed("HTTP 403")),
        (429, #"{"detail":"\#(secret)"}"#, .temporarilyUnavailable(.chatGPT)),
        (500, secret, .temporarilyUnavailable(.chatGPT)),
        (503, "", .temporarilyUnavailable(.chatGPT)),
    ]

    @Test(.timeLimit(.minutes(1)))
    func anAnswerIsNeitherShownNorWrittenDown() async throws {
        let log = Self.followLog()
        let desk = Desk()
        for answer in Self.answers {
            desk.server.update { $0.tokenTrouble = [.body(status: answer.status, answer.body)] }
            await #expect(throws: answer.error, "\(answer.status)") { try await desk.signInFirst() }
            try await desk.expectNothingLeft()
        }
        // The page's own words, too.
        desk.answer { ($0["code"], $0["error"], $0["error_description"]) = (nil, "server_error", Self.secret) }
        await #expect(throws: SubscriptionError.signInFailed("codex server_error")) { try await desk.signInFirst() }
        desk.answer { ($0["code"], $0["error"]) = (nil, Self.secret) }
        await #expect(throws: SubscriptionError.signInFailed("unexpected answer")) { try await desk.signInFirst() }

        // A renewal of either kind.
        for credential in [desk.server.codexCredential(), desk.server.formerCredential()] {
            for answer in Self.answers {
                try desk.sessions.adopt(credential, for: "ACCOUNT-1")
                desk.server.update { $0.tokenTrouble = [.body(status: answer.status, answer.body)] }
                let error = await #expect(throws: SubscriptionError.self) { try await desk.sessions.accessToken(for: "ACCOUNT-1", replacing: credential.tokens!.access) }
                #expect(error?.errorDescription?.contains("answer-secret") == false, "\(answer.status)")
            }
        }
        let written = try log()
        #expect(written.contains("sign-in ended") && written.contains("HTTP 400 invalid_request") && !written.contains("answer-secret"))
    }

    @Test(.timeLimit(.minutes(1)))
    func nothingSecretGetsIntoTheLog() async throws {
        let log = Self.followLog()
        let desk = Desk()
        // Other suites write to the same log: whatever must not be in it has a name of its own.
        let email = "mail-secret-1+a@example.com"
        desk.server.update {
            $0.subject = "subject-secret-1"
            $0.email = email
        }
        let account = try await desk.signInFirst().account
        _ = try await desk.signIn.signIn(.again(accountID: "ACCOUNT-1", account: account))
        let used = try await desk.sessions.accessToken(for: "ACCOUNT-1")
        desk.server.update { $0.tokenTrouble = [.network(.timedOut), .refusal(status: 503, code: "busy"), .refusal(status: 400, code: email), .refusal(status: 400, code: "invalid_grant")] }
        for _ in 0 ..< 4 { _ = try? await desk.sessions.accessToken(for: "ACCOUNT-1", replacing: used) }
        desk.server.update { $0.tokenTrouble = [.refusal(status: 400, code: "invalid_request")] }
        _ = try? await desk.signIn.signIn(.again(accountID: "ACCOUNT-1", account: account))
        desk.server.update { $0.subject = "subject-secret-2" }
        _ = try? await desk.signIn.signIn(.again(accountID: "ACCOUNT-1", account: account))

        let written = try log()
        #expect(written.contains("[Subscription]"))
        let queries = desk.server.read { $0.authorizeQueries }
        let secrets = ["code-secret-", "access-secret-", "refresh-secret-", "subject-secret-", "mail-secret-"] + queries.flatMap { [$0["state"], $0["code_challenge"]].compactMap(\.self) } + [used]
        for secret in secrets { #expect(!written.contains(secret), "\(secret.prefix(12))") }
        // Not by accident either.
        let kept = try #require(try desk.store.credential(for: "ACCOUNT-1"))
        #expect("\(kept) \(String(reflecting: kept))" == "SubscriptionCredential SubscriptionCredential")
    }
}
