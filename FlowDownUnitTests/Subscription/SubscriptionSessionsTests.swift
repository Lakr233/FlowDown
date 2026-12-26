@testable import FlowDown
import Combine
import Foundation
import os
import Storage
import Testing
import UIKit

@Suite(.serialized)
struct SubscriptionSessionsTests {
    private struct Desk {
        let server = ChatGPTTestServer()
        let store = SubscriptionCredentialMemoryStore()
        let sessions: SubscriptionSessions

        init(signOutLimit: Duration = .seconds(5)) {
            sessions = SubscriptionSessions(store: store, client: server.client, signOutLimit: signOutLimit, revocationPauses: [.zero, .zero])
        }

        /// Signed in before. `left` is what the access token still has, in seconds.
        @discardableResult
        func seed(_ accountID: String = "ACCOUNT-1", clientID: String = "oaiapp_1", left: TimeInterval, earliestRefreshAt: Date? = nil) throws -> SubscriptionCredential {
            let pair = server.issue(to: clientID)
            let credential = SubscriptionCredential(
                tokens: .init(
                    access: pair.access, refresh: pair.refresh, expiresAt: .now.addingTimeInterval(left),
                    earliestRefreshAt: earliestRefreshAt, scopes: ChatGPTOAuthClient.scopes,
                ),
                idToken: "id-secret", clientID: clientID, subject: "user-1", savedAt: .now,
            )
            try sessions.adopt(credential, for: accountID)
            return credential
        }

        var refreshes: Int { server.read { $0.tokenRequests.count } }
        func stored(_ accountID: String = "ACCOUNT-1") throws -> SubscriptionCredential.Tokens? { try store.credential(for: accountID)?.tokens }
    }

    // MARK: Renewing

    @Test(.timeLimit(.minutes(1)))
    func aTokenIsRenewedInItsLastFiveMinutes() async throws {
        let desk = Desk()
        let good = try desk.seed(left: 6 * 60)
        #expect(try await desk.sessions.accessToken(for: "account-1") == good.tokens?.access && desk.refreshes == 0)

        let old = try desk.seed(left: 4 * 60)
        let token = try await desk.sessions.accessToken(for: "ACCOUNT-1")
        #expect(token != old.tokens?.access && desk.refreshes == 1)
        let form = try #require(desk.server.read { $0.tokenRequests.first })
        #expect(form == ["grant_type": "refresh_token", "client_id": "oaiapp_1", "refresh_token": old.tokens?.refresh, "resource": "https://api.openai.com/v1"])

        let kept = try #require(try desk.store.credential(for: "ACCOUNT-1"))
        #expect(kept.tokens?.access == token && kept.tokens?.refresh != old.tokens?.refresh)
        #expect(kept.idToken == "id-secret" && kept.subject == "user-1")
        #expect(try await desk.sessions.accessToken(for: "ACCOUNT-1") == token && desk.refreshes == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func aGoodTokenIsNotRenewedBeforeOpenAIWantsIt() async throws {
        let desk = Desk()
        let good = try desk.seed(left: 60, earliestRefreshAt: .now.addingTimeInterval(30))
        #expect(try await desk.sessions.accessToken(for: "ACCOUNT-1") == good.tokens?.access && desk.refreshes == 0)

        try desk.seed(left: -1, earliestRefreshAt: .now.addingTimeInterval(30))
        _ = try await desk.sessions.accessToken(for: "ACCOUNT-1")
        #expect(desk.refreshes == 1)

        // In seconds or in words.
        for (value, time) in [(1_790_000_000 as Any, 1_790_000_000.0), ("2026-09-21T14:13:20Z", 1_790_000_000), ("soon", nil)] as [(Any, Double?)] {
            desk.server.update { $0.earliestRefreshAt = value }
            try desk.seed(left: -1)
            _ = try await desk.sessions.accessToken(for: "ACCOUNT-1")
            #expect(try desk.stored()?.earliestRefreshAt?.timeIntervalSince1970 == time)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func threeRequestsAtOnceRenewOnce() async throws {
        let desk = Desk()
        let old = try desk.seed(left: -1)
        desk.server.update { $0.tokenDelay = 0.3 }
        let sessions = desk.sessions
        let tokens = try await withThrowingTaskGroup(of: String.self) { group in
            for index in 0 ..< 3 {
                group.addTask {
                    index == 0 ? try await sessions.accessToken(for: "ACCOUNT-1", replacing: old.tokens!.access) : try await sessions.accessToken(for: "account-1")
                }
            }
            return try await group.reduce(into: [String]()) { $0.append($1) }
        }
        #expect(try tokens.count == 3 && Set(tokens) == [desk.stored()?.access] && desk.refreshes == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func accountsAreRenewedApart() async throws {
        let desk = Desk()
        try desk.seed("ONE", clientID: "oaiapp_1", left: -1)
        try desk.seed("TWO", clientID: "oaiapp_2", left: -1)
        async let one = desk.sessions.accessToken(for: "ONE")
        async let two = desk.sessions.accessToken(for: "TWO")
        #expect(try await one != two)
        #expect(desk.server.read { Set($0.tokenRequests.map { $0["client_id"] }) } == ["oaiapp_1", "oaiapp_2"])
    }

    @Test(.timeLimit(.minutes(1)))
    func whoStopsWaitingDoesNotStopTheRenewal() async throws {
        let desk = Desk()
        try desk.seed(left: -1)
        desk.server.update { $0.tokenDelay = 0.5 }
        let sessions = desk.sessions
        let impatient = Task { try await sessions.accessToken(for: "ACCOUNT-1") }
        while desk.refreshes == 0 { try await Task.sleep(for: .milliseconds(10)) }
        impatient.cancel()
        await #expect(throws: CancellationError.self) { try await impatient.value }
        #expect(try await sessions.accessToken(for: "ACCOUNT-1") == desk.stored()?.access && desk.refreshes == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func aRejectedTokenIsReplacedOnce() async throws {
        let desk = Desk()
        let old = try desk.seed(left: 3000)
        let new = try await desk.sessions.accessToken(for: "ACCOUNT-1", replacing: old.tokens!.access)
        #expect(new != old.tokens?.access && desk.refreshes == 1)
        // A slower request that still had the old one.
        #expect(try await desk.sessions.accessToken(for: "ACCOUNT-1", replacing: old.tokens!.access) == new && desk.refreshes == 1)
    }

    // MARK: Trouble

    @Test(.timeLimit(.minutes(1)))
    func troubleOnTheWayKeepsTheSignIn() async throws {
        let desk = Desk()
        let old = try desk.seed(left: -1)
        desk.server.update { $0.tokenTrouble = [.network(.notConnectedToInternet), .refusal(status: 503, code: "invalid_grant"), .refusal(status: 401, code: "invalid_client")] }
        await #expect(throws: URLError.self) { try await desk.sessions.accessToken(for: "ACCOUNT-1") }
        await #expect(throws: SubscriptionError.temporarilyUnavailable(.chatGPT)) { try await desk.sessions.accessToken(for: "ACCOUNT-1") }
        await #expect(throws: SubscriptionError.signInFailed("invalid_client")) { try await desk.sessions.accessToken(for: "ACCOUNT-1") }
        #expect(try desk.stored()?.refresh == old.tokens?.refresh && desk.sessions.state(for: "ACCOUNT-1") == .signedIn)
        #expect(try await desk.sessions.accessToken(for: "ACCOUNT-1") == desk.stored()?.access)

        // What is still good is used while OpenAI cannot be reached.
        let good = try desk.seed(left: 60)
        desk.server.update { $0.tokenTrouble = [.network(.notConnectedToInternet), .refusal(status: 502, code: "busy"), .network(.notConnectedToInternet)] }
        #expect(try await desk.sessions.accessToken(for: "ACCOUNT-1") == good.tokens?.access)
        #expect(try await desk.sessions.accessToken(for: "ACCOUNT-1") == good.tokens?.access)
        await #expect(throws: URLError.self) { try await desk.sessions.accessToken(for: "ACCOUNT-1", replacing: good.tokens!.access) }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [
        "invalid_grant", "invalid_refresh_token", "token_expired", "refresh_token_expired", "refresh_token_invalidated", "refresh_token_reused",
    ])
    func theseCodesEndTheSignIn(_ code: String) async throws {
        for trouble in [ChatGPTTestServer.Trouble.refusal(status: 400, code: code), .nestedRefusal(status: 401, code: code)] {
            let desk = Desk()
            try desk.seed(left: -1)
            _ = try desk.store.hostIDForSignIn()
            desk.server.update { $0.tokenTrouble = [trouble] }
            await #expect(throws: SubscriptionError.signInExpired(.chatGPT)) { try await desk.sessions.accessToken(for: "ACCOUNT-1") }
            #expect(desk.sessions.state(for: "ACCOUNT-1") == .expired && desk.sessions.states.value == ["account-1": .expired])
            // No token is left, only who it was, for the next sign-in.
            #expect(try desk.stored() == nil && desk.sessions.idTokenHint(for: "ACCOUNT-1") == "id-secret" && desk.store.hostID() != nil)
            await #expect(throws: SubscriptionError.signInExpired(.chatGPT)) { try await desk.sessions.accessToken(for: "ACCOUNT-1") }
            #expect(desk.refreshes == 1)
            // Also after the next launch.
            #expect(SubscriptionSessions(store: desk.store, client: desk.server.client).state(for: "ACCOUNT-1") == .expired)
        }
    }

    /// The app ended after OpenAI's answer and before it was saved: the token in the Keychain is used up.
    @Test(.timeLimit(.minutes(1)))
    func aLostAnswerEndsTheSignIn() async throws {
        let desk = Desk()
        try desk.seed(left: -1)
        _ = desk.server.issue(to: "oaiapp_1")
        await #expect(throws: SubscriptionError.signInExpired(.chatGPT)) { try await desk.sessions.accessToken(for: "ACCOUNT-1") }
        #expect(try desk.stored() == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func aNewerPairInTheKeychainIsUsed() async throws {
        let desk = Desk()
        var other = try desk.seed(left: -1)
        let pair = desk.server.issue(to: "oaiapp_1")
        other.tokens?.access = pair.access
        other.tokens?.refresh = pair.refresh
        other.tokens?.expiresAt = .now.addingTimeInterval(3000)
        let store = desk.store, newer = other
        // Somebody else renewed while the refusal was on its way here.
        let sessions = SubscriptionSessions(store: ReplacingStore(store, after: 2) { try? store.save(newer, for: "account-1") }, client: desk.server.client)
        #expect(try await sessions.accessToken(for: "ACCOUNT-1") == pair.access)
        #expect(desk.refreshes == 1 && sessions.state(for: "ACCOUNT-1") == .signedIn)
        #expect(try desk.stored()?.refresh == pair.refresh)
    }

    @Test(.timeLimit(.minutes(1)))
    func aPairTheKeychainDoesNotTakeIsNotLost() async throws {
        let desk = Desk()
        try desk.seed(left: -1)
        desk.store.refusesWrites = true
        for _ in 0 ..< 2 {
            await #expect(throws: SubscriptionError.keychainUnavailable) { try await desk.sessions.accessToken(for: "ACCOUNT-1") }
        }
        #expect(desk.refreshes == 1)
        desk.store.refusesWrites = false
        #expect(try await desk.sessions.accessToken(for: "ACCOUNT-1") == desk.stored()?.access && desk.refreshes == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func aKeychainThatCannotBeReadIsNotASignOut() async throws {
        let desk = Desk()
        try desk.seed(left: 3000)
        desk.store.refusesReads = true
        await #expect(throws: SubscriptionError.keychainUnavailable) { try await desk.sessions.accessToken(for: "ACCOUNT-1") }
        desk.sessions.reloadStates()
        #expect(desk.sessions.state(for: "ACCOUNT-1") == .signedIn && desk.refreshes == 0)

        // Started before the first unlock.
        let early = SubscriptionSessions(store: desk.store, client: desk.server.client)
        #expect(early.state(for: "ACCOUNT-1") == .signedOut)
        desk.store.refusesReads = false
        await MainActor.run { NotificationCenter.default.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil) }
        #expect(early.state(for: "ACCOUNT-1") == .signedIn)
    }

    @Test(.timeLimit(.minutes(1)))
    func takingThePlanAwayIsSaid() async throws {
        let desk = Desk()
        try desk.seed(left: -1)
        desk.server.update { $0.scope = "openid email offline_access" }
        await #expect(throws: SubscriptionError.notAllowed(.chatGPT)) { try await desk.sessions.accessToken(for: "ACCOUNT-1") }
        await #expect(throws: SubscriptionError.notAllowed(.chatGPT)) { try await desk.sessions.accessToken(for: "ACCOUNT-1") }
        #expect(desk.refreshes == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func neverSignedInAsksForASignIn() async throws {
        let desk = Desk()
        await #expect(throws: SubscriptionError.signInRequired(.chatGPT)) { try await desk.sessions.accessToken(for: "ACCOUNT-1") }
        await #expect(throws: SubscriptionError.signInRequired(.chatGPT)) { try await desk.sessions.accessToken(for: "ACCOUNT-1", replacing: "x") }
        #expect(desk.sessions.state(for: "ACCOUNT-1") == .signedOut && desk.refreshes == 0)
    }

    // MARK: Signing out

    @Test(.timeLimit(.minutes(1)))
    func signingOutRevokesAndDeletes() async throws {
        let desk = Desk()
        let hostID = try desk.store.hostIDForSignIn()
        let credential = try desk.seed(left: 3000)
        desk.server.update { $0.revokeTrouble = [.network(.networkConnectionLost), .refusal(status: 500, code: "busy")] }
        #expect(await desk.sessions.signOut("account-1"))
        let form: [String: String?] = ["token": credential.tokens?.refresh, "token_type_hint": "refresh_token", "client_id": "oaiapp_1"]
        #expect(desk.server.read { $0.revocations } == [form, form, form].map { $0.compactMapValues(\.self) })
        #expect(try desk.store.accountIDs().isEmpty && desk.store.hostID() == hostID && desk.sessions.state(for: "ACCOUNT-1") == .signedOut)
        await #expect(throws: SubscriptionError.signInRequired(.chatGPT)) { try await desk.sessions.accessToken(for: "ACCOUNT-1") }
        // Nothing to revoke any more.
        #expect(await desk.sessions.signOut("ACCOUNT-1"))
        #expect(desk.server.read { $0.revocations.count } == 3)
    }

    @Test(.timeLimit(.minutes(1)))
    func signingOutWithoutAConfirmationStillDeletes() async throws {
        let offline = [ChatGPTTestServer.Trouble](repeating: .network(.notConnectedToInternet), count: 3)
        let refused: [ChatGPTTestServer.Trouble] = [.refusal(status: 400, code: "invalid_client")]
        for (trouble, tries) in [(offline, 3), (refused, 1)] {
            let desk = Desk()
            try desk.seed(left: 3000)
            desk.server.update { $0.revokeTrouble = trouble }
            #expect(await !desk.sessions.signOut("ACCOUNT-1"))
            #expect(desk.server.read { $0.revocations.count } == tries)
            #expect(try desk.store.accountIDs().isEmpty && desk.sessions.state(for: "ACCOUNT-1") == .signedOut)
        }

        let slow = Desk(signOutLimit: .milliseconds(300))
        try slow.seed(left: 3000)
        slow.server.update { $0.revokeTrouble = [.hang] }
        #expect(await !slow.sessions.signOut("ACCOUNT-1"))
        #expect(try slow.store.accountIDs().isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func signingOutDuringARenewalRevokesTheNewToken() async throws {
        let desk = Desk()
        let old = try desk.seed(left: -1)
        desk.server.update { $0.tokenDelay = 0.4 }
        let sessions = desk.sessions
        let request = Task { try await sessions.accessToken(for: "ACCOUNT-1") }
        while desk.refreshes == 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await sessions.signOut("ACCOUNT-1"))
        await #expect(throws: SubscriptionError.signInRequired(.chatGPT)) { try await request.value }
        let revoked = desk.server.read { $0.revocations.map { $0["token"] } }
        #expect(revoked == [desk.server.read { $0.refreshTokens["oaiapp_1"] }] && revoked != [old.tokens?.refresh])
        #expect(try desk.store.accountIDs().isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func whatARenewalBringsTooLateIsNotKept() async throws {
        let desk = Desk(signOutLimit: .milliseconds(100))
        try desk.seed("OUT", clientID: "oaiapp_1", left: -1)
        try desk.seed("AGAIN", clientID: "oaiapp_2", left: -1)
        desk.server.update { $0.tokenDelay = 0.6 }
        let sessions = desk.sessions
        let out = Task { try await sessions.accessToken(for: "OUT") }
        let again = Task { try await sessions.accessToken(for: "AGAIN") }
        while desk.refreshes < 2 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await !sessions.signOut("OUT"))
        let fresh = try desk.seed("AGAIN", clientID: "oaiapp_2", left: 3000)
        await #expect(throws: SubscriptionError.signInRequired(.chatGPT)) { try await out.value }
        #expect(try await again.value == fresh.tokens?.access)
        #expect(try desk.store.credential(for: "OUT") == nil && desk.stored("AGAIN") == fresh.tokens)
    }

    @Test(.timeLimit(.minutes(1)))
    func accountsThatAreGoneAreSignedOut_andErasingLeavesNothing() async throws {
        let desk = Desk()
        try desk.seed("ONE", clientID: "oaiapp_1", left: 3000)
        try desk.seed("TWO", clientID: "oaiapp_2", left: 3000)
        await desk.sessions.purge(keeping: ["ONE"])
        #expect(try desk.store.accountIDs() == ["one"] && desk.server.read { $0.revocations.map { $0["client_id"] } } == ["oaiapp_2"])

        _ = try desk.store.hostIDForSignIn()
        desk.sessions.removeEverything()
        #expect(try desk.store.accountIDs().isEmpty && desk.store.hostID() == nil && desk.sessions.states.value.isEmpty)
        #expect(desk.sessions.state(for: "ONE") == .signedOut)
    }

    @Test(.timeLimit(.minutes(1)))
    func statesAreTold() async throws {
        let desk = Desk()
        let told = OSAllocatedUnfairLock<[SubscriptionSessions.State?]>(initialState: [])
        let subscription = desk.sessions.states.sink { states in told.withLock { $0.append(states["account-1"]) } }
        defer { subscription.cancel() }
        try desk.seed(left: 3000)
        _ = try await desk.sessions.accessToken(for: "ACCOUNT-1")
        await desk.sessions.signOut("ACCOUNT-1")
        #expect(told.withLock { $0 } == [nil, .signedIn, .signedOut])
    }

    // MARK: Models

    @Test(.timeLimit(.minutes(1)))
    func theModelListUsesOneNewTokenWhenTheOldOneIsRejected() async throws {
        let desk = Desk()
        let old = try desk.seed(left: 3000)
        desk.server.update { $0.accessTokens = [] }
        #expect(try await desk.sessions.modelList(for: "ACCOUNT-1").map(\.identifier) == ["gpt-6.2-sol"])
        #expect(try desk.server.read { $0.modelTokens } == [old.tokens?.access, desk.stored()?.access] && desk.refreshes == 1)
    }
}

/// Changes what is stored at the `count`th time somebody looks, as another process would.
private final class ReplacingStore: SubscriptionCredentialStoring, @unchecked Sendable {
    private let store: SubscriptionCredentialMemoryStore
    private let count: Int
    private let change: @Sendable () -> Void
    private let looks = OSAllocatedUnfairLock(initialState: 0)

    init(_ store: SubscriptionCredentialMemoryStore, after count: Int, _ change: @escaping @Sendable () -> Void) {
        self.store = store
        self.count = count
        self.change = change
    }

    func credential(for accountID: String) throws -> SubscriptionCredential? {
        let look = looks.withLock { looks in
            looks += 1
            return looks
        }
        // The launch looks once, the request once, the renewal once before it asks and once after the refusal.
        if look == count + 2 { change() }
        return try store.credential(for: accountID)
    }

    func save(_ credential: SubscriptionCredential, for accountID: String) throws { try store.save(credential, for: accountID) }
    func removeCredential(for accountID: String) throws { try store.removeCredential(for: accountID) }
    func accountIDs() throws -> Set<String> { try store.accountIDs() }
    func hostID() throws -> String? { try store.hostID() }
    func saveHostID(_ hostID: String) throws { try store.saveHostID(hostID) }
    func removeEverything() -> Bool { store.removeEverything() }
}
