@testable import FlowDown
import Foundation
import Testing

/// What a service says about its answer: whole, cut off, or over a limit.
@Suite(.serialized)
struct KeyboardAnswerTests {
    typealias Answer = Result<String, KeyboardServiceFailure>

    private static func respond(to request: URLRequest, status: Int, body: String) -> (Data, HTTPURLResponse) {
        (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }

    private static func credentials(for account: KeyboardSubscriptionAccount) throws -> KeyboardCredentialManager {
        let store = KeyboardMemoryCredentialStore()
        try store.save(makeSampleStoredCredential(provider: account.provider.rawValue), for: account.accountID)
        return KeyboardCredentialManager(store: store, lockDirectory: nil)
    }

    private func edit(with provider: KeyboardSubscriptionProvider, status: Int = 200, body: String) async throws -> Answer {
        let account = makeSampleAccount(provider: provider)
        let service = try KeyboardTextActionService(
            credentialManager: Self.credentials(for: account),
            httpExecutor: { Self.respond(to: $0, status: status, body: body) },
        )
        return await service.edit("Hello", instructions: "instructions", model: makeSampleTextModel(account))
    }

    // MARK: - Cut off

    private static func stream(_ events: String...) -> String {
        events.map { "data: \($0)\n\n" }.joined()
    }

    /// Every format, in one piece and streamed. END stands for how the answer ended.
    private static let formats: [(KeyboardSubscriptionProvider, String, String, String)] = [
        (.openRouter, #"{"choices":[{"message":{"content":"Text"},"finish_reason":"END"}]}"#, "stop", "length"),
        (.openRouter, stream(
            #"{"choices":[{"delta":{"content":"Text"},"finish_reason":""}]}"#,
            #"{"choices":[{"delta":{},"finish_reason":"END"}]}"#,
            "[DONE]",
        ), "stop", "length"),
        (.claude, #"{"content":[{"type":"text","text":"Text"}],"stop_reason":"END"}"#, "end_turn", "max_tokens"),
        (.chatGPT, #"{"status":"END","output":[{"type":"message","content":[{"type":"output_text","text":"Text"}]}]}"#, "completed", "incomplete"),
        (.chatGPT, stream(
            #"{"type":"response.output_text.delta","delta":"Text"}"#,
            #"{"type":"response.END","response":{"status":"END"}}"#,
        ), "completed", "incomplete"),
        (.googleAIUltra, #"{"status":"END","outputs":[{"type":"text","text":"Text"}]}"#, "completed", "incomplete"),
        (.googleAIUltra, stream(
            #"{"event_type":"content.delta","delta":{"type":"text","text":"Text"}}"#,
            #"{"event_type":"interaction.completed","interaction":{"status":"END"}}"#,
        ), "completed", "incomplete"),
        (.trae, #"{"response":"Text","finish_reason":"END"}"#, "stop", "length"),
        (.trae, stream(#"{"response":"Text"}"#) + "event: done\n" + stream(#"{"finish_reason":"END"}"#), "stop", "length"),
    ]

    @Test(arguments: formats)
    func `Only a whole answer replaces the text`(provider: KeyboardSubscriptionProvider, body: String, whole: String, cutOff: String) async throws {
        #expect(try await edit(with: provider, body: body.replacingOccurrences(of: "END", with: whole)) == .success("Text"))
        #expect(try await edit(with: provider, body: body.replacingOccurrences(of: "END", with: cutOff)) == .failure(.failed))
        // The connection closed after the first piece.
        if let piece = body.range(of: "\n\n") {
            #expect(try await edit(with: provider, body: String(body[..<piece.upperBound])) == .failure(.failed))
        }
    }

    // MARK: - Limits

    @Test(arguments: [
        (.openRouter, #"{"error":{"code":403,"message":"Key limit exceeded (total limit). Manage it using https://openrouter.ai/settings/keys"}}"#, .usageLimit),
        (.openRouter, #"{"error":{"code":403,"message":"This request requires more credits"}}"#, .usageLimit),
        (.openRouter, #"{"error":{"code":403,"message":"Forbidden","metadata":{"limit_source":"openrouter_key_limit"}}}"#, .usageLimit),
        (.openRouter, #"{"error":{"code":403,"message":"Forbidden","metadata":{"limit_source":"openrouter_member_budget"}}}"#, .usageLimit),
        // Only what OpenRouter says counts, not the text of the person.
        (.openRouter, #"{"error":{"code":403,"message":"Your input was flagged","metadata":{"flagged_input":"credits, quota"}}}"#, .failed),
        (.openRouter, "{}", .failed),
        (.googleAIUltra, #"{"error":{"code":403,"message":"The quota project is missing"}}"#, .failed),
    ] as [(KeyboardSubscriptionProvider, String, KeyboardServiceFailure)])
    func `A 403 of OpenRouter about a limit is the usage limit`(provider: KeyboardSubscriptionProvider, body: String, failure: KeyboardServiceFailure) async throws {
        #expect(try await edit(with: provider, status: 403, body: body) == .failure(failure))
    }
}
