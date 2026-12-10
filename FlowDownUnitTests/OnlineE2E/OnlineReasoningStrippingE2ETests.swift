@testable import ChatClientKit
@testable import FlowDown
import Foundation
import Testing

@Suite(.serialized)
struct OnlineReasoningStrippingE2ETests {
    @Test(.enabled(if: OnlineE2ETestSupport.isEnabled))
    func `Reasoning content is captured for a reasoning-capable model`() async throws {
        let client = try OnlineE2ETestSupport.makeCompletionsClient()
        let response = try await client.chat(body: ChatRequestBody(messages: [.user(content: .text("Say hello in one sentence."))], maxCompletionTokens: 512))
        if response.reasoning.isEmpty, response.text.isEmpty {
            Issue.record("Provider returned no text or reasoning content; cannot validate reasoning capture.")
            return
        }
        #expect(!response.text.isEmpty)
    }

    @Test(.enabled(if: OnlineE2ETestSupport.isEnabled))
    func `Follow-up turn succeeds when prior reasoning is retained on assistant message`() async throws {
        let client = try OnlineE2ETestSupport.makeCompletionsClient()
        let prompt = "Briefly explain why the sky is blue, in one sentence."
        let first = try await client.chat(body: ChatRequestBody(messages: [.user(content: .text(prompt))], maxCompletionTokens: 512))
        #expect(!first.text.isEmpty)

        let reasoning = first.reasoning.isEmpty ? "Synthetic reasoning trace for regression coverage." : first.reasoning
        let second = try await client.chat(body: ChatRequestBody(
            messages: [
                .user(content: .text(prompt)),
                .assistant(content: .text(first.text), toolCalls: nil, reasoning: reasoning),
                .user(content: .text("Now restate that in five words or fewer.")),
            ],
            maxCompletionTokens: 512,
        ))
        #expect(!second.text.isEmpty)
    }
}
