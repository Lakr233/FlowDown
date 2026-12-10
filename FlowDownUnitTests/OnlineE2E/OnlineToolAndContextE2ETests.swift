@testable import ChatClientKit
@testable import FlowDown
import Foundation
@testable import Storage
import Testing

@Suite(.serialized)
struct OnlineToolAndContextE2ETests {
    static let responseFormats = OnlineE2ETestSupport.responseFormats

    private static let addNumbersTool = ChatRequestBody.Tool.function(
        name: "add_numbers", description: "Add two integers and return the sum.",
        parameters: ["type": "object", "properties": ["a": ["type": "integer"], "b": ["type": "integer"]], "required": ["a", "b"]],
        strict: true,
    )
    private static let lookupPopulationTool = ChatRequestBody.Tool.function(
        name: "lookup_population", description: "Returns the population for a given city name in millions (approximate).",
        parameters: ["type": "object", "properties": ["city": ["type": "string"]], "required": ["city"]],
        strict: true,
    )

    private func send(_ client: any ChatService, _ messages: [ChatRequestBody.Message], maxTokens: Int = 256, tools: [ChatRequestBody.Tool]? = nil) async throws -> ChatResponse {
        try await OnlineE2ETestSupport.collect(client, body: ChatRequestBody(messages: messages, maxCompletionTokens: maxTokens, temperature: 0, tools: tools))
    }

    @Test(.enabled(if: OnlineE2ETestSupport.isEnabled), arguments: OnlineToolAndContextE2ETests.responseFormats)
    func `single round tool call produces final answer with tool output`(responseFormat: CloudModel.ResponseFormat) async throws {
        try #require(OnlineE2ETestSupport.isEnabled(for: responseFormat))
        let client = try OnlineE2ETestSupport.makeClient(for: responseFormat)
        let prompt = """
        Use the add_numbers tool exactly once with a=17 and b=25.
        First turn: emit the tool call and stop.
        After the tool result arrives, reply with the final sum and include the number 42.
        """

        var messages: [ChatRequestBody.Message] = [.user(content: .text(prompt))]
        let first = try await send(client, messages, tools: [Self.addNumbersTool])
        let call = try #require(first.tools.first, "Expected a tool call from the model.")
        #expect(call.name == "add_numbers" && call.args.contains("\"a\"") && call.args.contains("\"b\""))

        messages += OnlineE2ETestSupport.toolExchange(call, result: "42")
        let final = try await send(client, messages)
        #expect(!final.text.isEmpty, "Expected final assistant text after tool output.")
        #expect(final.text.contains("42"), "Expected final answer to include the tool result.")
    }

    @Test(.enabled(if: OnlineE2ETestSupport.isEnabled), arguments: OnlineToolAndContextE2ETests.responseFormats)
    func `sequential tool calls chain through two rounds`(responseFormat: CloudModel.ResponseFormat) async throws {
        try #require(OnlineE2ETestSupport.isEnabled(for: responseFormat))
        let client = try OnlineE2ETestSupport.makeClient(for: responseFormat)
        let tools = [Self.lookupPopulationTool, Self.addNumbersTool]
        let prompt = """
        You have two tools: lookup_population(city) and add_numbers(a, b).
        1. First, call lookup_population for "Tokyo" and stop.
        2. When the population result arrives, call lookup_population for "Osaka" and stop.
        3. After both values are known, call add_numbers with a=<tokyo> b=<osaka> and stop.
        4. Finally, report the combined population in millions, including the exact total you receive from add_numbers.
        Always call exactly one tool per turn.
        """

        var messages: [ChatRequestBody.Message] = [.user(content: .text(prompt))]
        for (name, arg, output) in [("lookup_population", "tokyo", "14"), ("lookup_population", "osaka", "3"), ("add_numbers", nil as String?, "17")] {
            let round = try await send(client, messages, tools: tools)
            let call = try #require(round.tools.first, "Expected a tool call for \(name).")
            #expect(call.name == name)
            if let arg { #expect(call.args.lowercased().contains(arg)) }
            messages += OnlineE2ETestSupport.toolExchange(call, result: output)
        }

        let final = try await send(client, messages, maxTokens: 512, tools: tools)
        #expect(!final.text.isEmpty, "Expected the model to produce a final natural-language answer.")
        #expect(final.text.contains("17"), "Final answer should cite the add_numbers tool result. Got: \(final.text)")
    }

    @Test(.enabled(if: OnlineE2ETestSupport.isEnabled), arguments: OnlineToolAndContextE2ETests.responseFormats)
    func `multi turn conversation recalls earlier user facts`(responseFormat: CloudModel.ResponseFormat) async throws {
        try #require(OnlineE2ETestSupport.isEnabled(for: responseFormat))
        let client = try OnlineE2ETestSupport.makeClient(for: responseFormat)
        var messages: [ChatRequestBody.Message] = [
            .system(content: .text("You answer concisely and truthfully, reusing prior facts.")),
            .user(content: .text("Hi! Remember two things: my name is Priya and my favorite drink is oolong tea. Reply with a short acknowledgment.")),
        ]

        let turn1 = try await send(client, messages, maxTokens: 128)
        #expect(!turn1.text.isEmpty, "Expected acknowledgment on first turn.")

        messages += [.assistant(content: .text(turn1.text)), .user(content: .text("What did I tell you my name was? Answer with just the name."))]
        let turn2 = try await send(client, messages)
        #expect(turn2.text.localizedCaseInsensitiveContains("Priya"), "Expected the model to recall the name 'Priya'. Got: \(turn2.text)")

        messages += [.assistant(content: .text(turn2.text)), .user(content: .text("And what is my favorite drink? Answer with just the drink name."))]
        let turn3 = try await send(client, messages)
        #expect(turn3.text.localizedCaseInsensitiveContains("oolong"), "Expected the model to recall 'oolong tea'. Got: \(turn3.text)")
    }
}
