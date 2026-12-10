@testable import ChatClientKit
@testable import FlowDown
import Foundation
@testable import Storage
import Testing

@Suite(.serialized)
struct OnlineCacheUsageE2ETests {
    @Test
    func `chat completions usage decoder reads input and output cache fields`() throws {
        let payload = #"{"usage":{"prompt_tokens":1200,"completion_tokens":42,"total_tokens":1242,"prompt_tokens_details":{"cached_tokens":1024},"completion_tokens_details":{"cached_tokens":8}}}"#
        let response = try decodeUsage(Data(payload.utf8))
        #expect(response.cachedInputTokens == 1024 && response.cachedOutputTokens == 8)
    }

    @Test(.enabled(if: OnlineE2ETestSupport.isEnabled(for: .chatCompletions)), .timeLimit(.minutes(2)))
    func `chat completions reports cached input tokens after repeated long prefix`() async throws {
        let probeID = UUID().uuidString
        let repeated = (1 ... 50).map { "flowdown-cache-probe-\(probeID)-\($0)" }.joined(separator: " ")
        let prefix = "You are a cache usage probe. The following deterministic prefix must be kept identical across repeated requests.\n\(repeated)"
        let body = ChatRequestBody(messages: [.system(content: .text(prefix)), .user(content: .text("Reply with OK."))], maxCompletionTokens: 128, temperature: 0)

        var usages: [ChatCompletionsUsageProbeResponse.Usage] = []
        for attempt in 1 ... 5 {
            let usage = try await OnlineE2ETestSupport.retryingTransientErrors { try await fetchUsageOnce(body: body) }
            usages.append(usage)
            if usage.cachedInputTokens >= usage.promptTokens / 2 { break }
            try await Task.sleep(for: .seconds(Double(attempt)))
        }

        let first = try #require(usages.first)
        let hit = try #require(usages.first { $0.cachedInputTokens >= $0.promptTokens / 2 }, "Expected a repeated long prompt to report cached input tokens. Usages: \(usages)")
        #expect(first.promptTokens == hit.promptTokens && hit.cachedInputTokens < hit.promptTokens && hit.completionTokens > 0)
    }

    private func fetchUsageOnce(body: ChatRequestBody) async throws -> ChatCompletionsUsageProbeResponse.Usage {
        let client = try OnlineE2ETestSupport.makeCompletionsClient()
        let (data, response) = try await URLSession.shared.data(for: try client.makeURLRequest(body: client.resolve(body: body, stream: false)))
        if let http = response as? HTTPURLResponse, !(200 ..< 300).contains(http.statusCode) {
            throw NSError(domain: "OnlineCacheUsageE2ETests", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode): \(String(data: data, encoding: .utf8) ?? "<binary>")"])
        }
        return try decodeUsage(data)
    }

    private func decodeUsage(_ data: Data) throws -> ChatCompletionsUsageProbeResponse.Usage {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(ChatCompletionsUsageProbeResponse.self, from: data).usage
    }
}

private struct ChatCompletionsUsageProbeResponse: Decodable {
    let usage: Usage

    struct Usage: Decodable, CustomStringConvertible {
        let promptTokens: Int
        let completionTokens: Int
        let totalTokens: Int
        let promptTokensDetails: TokenDetails?
        let completionTokensDetails: TokenDetails?

        var cachedInputTokens: Int { promptTokensDetails?.cachedTokens ?? 0 }
        var cachedOutputTokens: Int { completionTokensDetails?.cachedTokens ?? 0 }
        var description: String {
            "prompt=\(promptTokens), completion=\(completionTokens), total=\(totalTokens), cachedInput=\(cachedInputTokens), cachedOutput=\(cachedOutputTokens)"
        }
    }

    struct TokenDetails: Decodable { let cachedTokens: Int? }
}
