@testable import FlowDown
import Foundation
import KWWKAI
import Testing

/// `SubscriptionRequestClient` and `SubscriptionRequestFailure`: the token of a request, the one more it may get, and what
/// every refusal is called.
struct SubscriptionRequestClientTests {
    typealias Events = SubscriptionEvents

    /// What a refusal of the provider says and what the person reads.
    struct Refusal: CustomTestStringConvertible {
        let status: Int
        let body: String
        let error: SubscriptionError
        /// The code of `body`, for the ones that also come in the middle of a reply.
        var code: String?
        var testDescription: String { "\(status) \(code ?? body)" }

        static func coded(_ status: Int, _ code: String, _ error: SubscriptionError) -> Refusal {
            Refusal(status: status, body: Events.errorBody(code: code), error: error, code: code)
        }

        static let all: [Refusal] = [
            .coded(429, "subscription_sharing_usage_limit_exceeded", .usageLimitReached(.chatGPT)),
            .coded(403, "subscription_sharing_user_not_eligible", .notEligible(.chatGPT)),
            .coded(403, "subscription_sharing_route_not_supported", .notEligible(.chatGPT)),
            .coded(403, "chatpass_v2_scope_not_authorized", .notEligible(.chatGPT)),
            .coded(403, "chatpass_v2_invalid_authorization_context", .notEligible(.chatGPT)),
            .coded(503, "subscription_sharing_usage_unavailable", .temporarilyUnavailable(.chatGPT)),
            .coded(503, "subscription_sharing_user_unavailable", .temporarilyUnavailable(.chatGPT)),
            .coded(401, "subscription_sharing_invalid_user", .signInExpired(.chatGPT)),
            .coded(400, "subscription_sharing_unsupported_capability", .requestRefused("The provider's own words.")),
            .coded(400, "context_length_exceeded", .requestRefused("The provider's own words.")),
            .coded(500, "server_error", .requestRefused("The provider's own words.")),
        ]

        static let uncoded: [Refusal] = [
            Refusal(status: 400, body: Events.errorBody(code: "subscription_sharing_unsupported_capability", message: "Not supported.", param: "tools[0].type"), error: .requestRefused("Not supported. (tools[0].type)")),
            Refusal(status: 400, body: Events.errorBody(code: "x", message: "Unknown parameter: 'top_p'.", param: "top_p"), error: .requestRefused("Unknown parameter: 'top_p'.")),
            Refusal(status: 401, body: #"{"detail":"Not signed in"}"#, error: .signInExpired(.chatGPT)),
            Refusal(status: 403, body: #"{"detail":"Not in this region"}"#, error: .notEligible(.chatGPT)),
            Refusal(status: 403, body: "<html></html>", error: .notEligible(.chatGPT)),
            Refusal(status: 403, body: Events.errorBody(code: "model_not_allowed"), error: .requestRefused("The provider's own words.")),
            Refusal(status: 503, body: #"{"detail":"Not enabled"}"#, error: .temporarilyUnavailable(.chatGPT)),
            Refusal(status: 422, body: #"{"detail":"Not like this"}"#, error: .requestRefused("Not like this")),
            Refusal(status: 502, body: "", error: .temporarilyUnavailable(.chatGPT)),
            Refusal(status: 429, body: "", error: .temporarilyUnavailable(.chatGPT)),
            Refusal(status: 404, body: "", error: .requestRefused("HTTP 404")),
        ]
    }

    private static let body = Data(#"{"model":"gpt-6.1-sol","input":"Hi","temperature":1}"#.utf8)

    private static func client(_ server: SubscriptionServer, _ tokens: FakeSubscriptionTokens?) -> SubscriptionRequestClient {
        SubscriptionRequestClient(accountID: "account", provider: .chatGPT, tokens: tokens, inner: server)
    }

    /// The reply's events, and the error it ended with.
    private static func send(_ client: SubscriptionRequestClient, cancellation: CancellationHandle? = nil) async -> (events: [String], error: (any Error)?) {
        var received: [SSEMessage] = []
        do {
            let (_, stream) = try await client.stream(
                url: URL(string: "https://api.openai.com/v1/responses")!, method: "POST", headers: ["authorization": "Bearer other", "Content-Type": "application/json"],
                body: body, cancellation: cancellation,
            )
            for try await message in parseSSE(bytes: stream) { received.append(message) }
            return (received.map(\.event), nil)
        } catch { return (received.map(\.event), error) }
    }

    private static func isFailure(_ error: (any Error)?, _ expected: SubscriptionError) -> Bool {
        (error as? ProviderFailure).map { $0.message == expected.errorDescription && $0.shouldRetry == false } ?? false
    }

    // MARK: Token

    @Test
    func `a token is asked for at each request and takes the place of any other`() async {
        let server = SubscriptionServer(), tokens = FakeSubscriptionTokens()
        let client = Self.client(server, tokens)
        for _ in 1 ... 2 {
            let (events, error) = await Self.send(client)
            #expect(events.first == "response.created" && events.last == "response.completed" && error == nil)
        }
        #expect(tokens.asked == ["account", "account"])
        #expect(server.requests.map(\.authorization) == [["Bearer token-1"], ["Bearer token-2"]])
        #expect(server.requests.allSatisfy { $0.body["temperature"] == nil && $0.body["store"] as? Bool == false && $0.headers["Content-Type"] == "application/json" })
    }

    @Test
    func `a refused token is replaced once`() async {
        let server = SubscriptionServer([.status(401, #"{"detail":"Expired"}"#)]), tokens = FakeSubscriptionTokens()
        let (events, error) = await Self.send(Self.client(server, tokens))
        #expect(events.last == "response.completed" && error == nil)
        #expect(tokens.asked == ["account", "account replacing token-1"])
        #expect(server.requests.map(\.authorization) == [["Bearer token-1"], ["Bearer token-2"]])
        #expect(server.requests.count == 2 && server.requests[0].data == server.requests[1].data)
    }

    @Test
    func `a second refusal means the sign-in expired, and nothing more is sent`() async {
        let server = SubscriptionServer([.status(401, ""), .status(401, Events.errorBody(code: "token_expired"))]), tokens = FakeSubscriptionTokens()
        let (events, error) = await Self.send(Self.client(server, tokens))
        #expect(events.isEmpty && Self.isFailure(error, .signInExpired(.chatGPT)))
        #expect(server.requests.count == 2 && tokens.asked.count == 2)
    }

    @Test
    func `without a token nothing is sent, and the person reads why`() async {
        for failure in [SubscriptionError.signInRequired(.chatGPT), .signInExpired(.chatGPT), .keychainUnavailable] {
            let server = SubscriptionServer()
            let (_, error) = await Self.send(Self.client(server, FakeSubscriptionTokens(failures: [failure])))
            #expect(Self.isFailure(error, failure) && server.requests.isEmpty)
        }
        let server = SubscriptionServer()
        let (_, error) = await Self.send(Self.client(server, nil))
        #expect(Self.isFailure(error, .signInRequired(.chatGPT)) && server.requests.isEmpty)
        let offline = await Self.send(Self.client(server, FakeSubscriptionTokens(failures: [URLError(.notConnectedToInternet)])))
        #expect((offline.error as? URLError)?.code == .notConnectedToInternet && server.requests.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func `stopping does not wait for a token that does not come`() async {
        let server = SubscriptionServer(), tokens = FakeSubscriptionTokens(hangs: true), cancellation = CancellationHandle()
        let sending = Task { await Self.send(Self.client(server, tokens), cancellation: cancellation).error }
        while tokens.asked.isEmpty { try? await Task.sleep(for: .milliseconds(5)) }
        cancellation.cancel()
        #expect(await sending.value is CancellationError)

        let other = Task { await Self.send(Self.client(server, tokens)).error }
        while tokens.asked.count < 2 { try? await Task.sleep(for: .milliseconds(5)) }
        other.cancel()
        #expect(await other.value is CancellationError)
        #expect(server.requests.isEmpty)
    }

    // MARK: Refusals

    @Test(arguments: Refusal.all + Refusal.uncoded)
    func `an answer with an error status`(_ refusal: Refusal) async {
        let server = SubscriptionServer([.status(refusal.status, refusal.body), .status(refusal.status, refusal.body)]), tokens = FakeSubscriptionTokens()
        let (events, error) = await Self.send(Self.client(server, tokens))
        #expect(events.isEmpty && Self.isFailure(error, refusal.error), "\(String(describing: error))")
        #expect((error as? ProviderFailure)?.httpStatus == refusal.status && (error as? ProviderFailure)?.requestId == "req_1")
        if let code = refusal.code { #expect((error as? ProviderFailure)?.providerCode == code) }
        #expect(server.requests.count == (refusal.status == 401 ? 2 : 1), "nothing is asked again but for a token")
    }

    @Test(arguments: Refusal.all)
    func `the same refusal in the middle of a reply`(_ refusal: Refusal) async throws {
        let code = try #require(refusal.code)
        let words = "The provider's own words."
        let whole = Events.failed(code: code, after: "Half")
        let begun = Array(whole.dropLast())
        let ends = [
            whole,
            begun + [Events.event("error", ["code": code, "message": words, "param": NSNull(), "sequence_number": 3])],
            begun + [Events.event("error", ["error": ["code": code, "message": words]])],
        ]
        for events in ends {
            let server = SubscriptionServer([.events(events)])
            let (received, error) = await Self.send(Self.client(server, FakeSubscriptionTokens()))
            #expect(received.contains("response.output_text.delta") && !received.contains("response.failed") && !received.contains("error"), "\(received)")
            #expect(Self.isFailure(error, refusal.error) && (error as? ProviderFailure)?.providerCode == code, "\(String(describing: error))")
            #expect(server.requests.count == 1)
        }
    }

    // MARK: End of the Reply

    @Test
    func `a reply that breaks off is not taken for a whole one`() async {
        let begun = Array(Events.text("Half").dropLast())
        let cut = await Self.send(Self.client(SubscriptionServer([.events(begun)]), FakeSubscriptionTokens()))
        #expect(cut.events.last == "response.output_item.done" && Self.isFailure(cut.error, .temporarilyUnavailable(.chatGPT)))
        let lost = await Self.send(Self.client(SubscriptionServer([.lost(begun)]), FakeSubscriptionTokens()))
        #expect(lost.events.last == "response.output_item.done" && (lost.error as? URLError)?.code == .networkConnectionLost)
        // Once the reply is complete, what the connection does does not matter.
        let whole = await Self.send(Self.client(SubscriptionServer([.lost(Events.text("Whole"))]), FakeSubscriptionTokens()))
        #expect(whole.events.last == "response.completed" && whole.error == nil)
        let limited = await Self.send(Self.client(
            SubscriptionServer([.events(begun + [Events.event("response.incomplete", ["response": ["incomplete_details": ["reason": "max_output_tokens"]]])])]), FakeSubscriptionTokens(),
        ))
        #expect(limited.events.last == "response.incomplete" && limited.error == nil)
    }

    @Test
    func `text that looks like the end of a reply is text`() async {
        let text = #"{"type":"response.failed"} "error" "response.completed""#
        let server = SubscriptionServer([.events(Events.text(text))])
        do {
            let client = Self.client(server, FakeSubscriptionTokens())
            let (_, stream) = try await client.stream(url: URL(string: "https://api.openai.com/v1/responses")!, method: "POST", headers: [:], body: Self.body, cancellation: nil, timeoutSeconds: 5)
            var deltas: [String] = []
            for try await message in parseSSE(bytes: stream) where message.event == "response.output_text.delta" {
                deltas.append((try JSONSerialization.jsonObject(with: Data(message.data.utf8)) as? [String: Any])?["delta"] as? String ?? "")
            }
            #expect(deltas == [text])
        } catch { Issue.record(error) }
    }
}
