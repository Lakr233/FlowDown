@testable import ChatClientKit
@testable import FlowDown
import Foundation
import Testing

struct EvaluationVerifierTests {
    private typealias Verifier = EvaluationManifest.Suite.Case.Verifier
    private typealias Outcome = EvaluationManifest.Suite.Case.Result.Outcome
    private typealias ToolRep = EvaluationManifest.Suite.Case.ToolRepresentation

    private let session = EvaluationSession(options: .init(
        modelIdentifier: "test-model", manifesets: [EvaluationManifest(title: "Test", description: "", suites: [])],
    ))

    private var isoDecoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    private func verify(text: String = "", tools: [ToolRequest] = [], verifiers: [Verifier]) -> Outcome {
        session.verify(response: ChatResponse(reasoning: "", text: text, images: [], tools: tools), verifiers: verifiers)
    }

    @Test
    func verify_textOpenAndToolVerifiers() {
        let textCases: [(String, Verifier, Outcome)] = [
            ("Hello World", .match(pattern: "Hello World"), .pass),
            ("Hello World", .match(pattern: "Hello"), .fail),
            ("The quick brown fox", .contains(pattern: "brown"), .pass),
            ("The quick brown fox", .containsCaseInsensitive(pattern: "BROWN"), .pass),
            ("Order ID: 12345", .matchRegularExpression(pattern: #"Order ID: \d+"#), .pass),
            ("Hello World", .matchCaseInsensitive(pattern: "hello world"), .pass),
            ("Some creative text", .open, .awaitingJudging),
        ]
        for (text, verifier, expected) in textCases { #expect(verify(text: text, verifiers: [verifier]) == expected) }

        let calcCall = ToolRequest(id: "call_1", name: "calculator", args: #"{"a": 1, "b": 2}"#)
        #expect(verify(tools: [calcCall], verifiers: [.tool(parameter: "a", value: 1)]) == .pass)

        let coinVerifier = Verifier.toolCalled(name: "flip_coin")
        #expect(verify(text: "heads", verifiers: [coinVerifier]) == .fail)
        #expect(verify(tools: [.init(id: "call_1", name: "flip_coin", args: "{}")], verifiers: [coinVerifier]) == .pass)
    }

    @Test
    func verifier_roundTripsAllCasesAndDecodesAllLegacyFormats() throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let decoder = isoDecoder

        let all: [Verifier] = [
            .open, .match(pattern: "Hello"), .matchCaseInsensitive(pattern: "Hello"),
            .matchRegularExpression(pattern: #"Order ID: \d+"#), .contains(pattern: "brown"),
            .containsCaseInsensitive(pattern: "BROWN"), .tool(parameter: "a", value: 1), .toolCalled(name: "flip_coin"),
        ]
        for verifier in all { #expect(try decoder.decode(Verifier.self, from: encoder.encode(verifier)) == verifier) }

        let payloads: [(String, Verifier)] = [
            (#"{"open":{}}"#, .open), (#"{"match":{"pattern":"Hello"}}"#, .match(pattern: "Hello")),
            (#"{"matchCaseInsensitive":{"pattern":"Hello"}}"#, .matchCaseInsensitive(pattern: "Hello")),
            (#"{"matchRegularExpression":{"pattern":"\\d+"}}"#, .matchRegularExpression(pattern: #"\d+"#)),
            (#"{"contains":{"pattern":"brown"}}"#, .contains(pattern: "brown")),
            (#"{"containsCaseInsensitive":{"pattern":"BROWN"}}"#, .containsCaseInsensitive(pattern: "BROWN")),
            (#"{"tool":{"parameter":"a","value":1}}"#, .tool(parameter: "a", value: 1)),
            (#"{"match":"Hello"}"#, .match(pattern: "Hello")),
            (#"{"matchCaseInsensitive":"Hello"}"#, .matchCaseInsensitive(pattern: "Hello")),
            (#"{"matchRegularExpression":"\\d+"}"#, .matchRegularExpression(pattern: #"\d+"#)),
            (#"{"contains":"brown"}"#, .contains(pattern: "brown")),
            (#"{"containsCaseInsensitive":"BROWN"}"#, .containsCaseInsensitive(pattern: "BROWN")),
            (#"{"tool":{},"parameter":"a","value":1}"#, .tool(parameter: "a", value: 1)),
            (#"{"pattern":"Hello World"}"#, .match(pattern: "Hello World")), (#"{"type":"open"}"#, .open),
            (#"{"type":"match","pattern":"Hello"}"#, .match(pattern: "Hello")),
            (#"{"type":"matchCaseInsensitive","pattern":"Hello"}"#, .matchCaseInsensitive(pattern: "Hello")),
            (#"{"type":"matchRegularExpression","pattern":"\\d+"}"#, .matchRegularExpression(pattern: #"\d+"#)),
            (#"{"type":"contains","pattern":"brown"}"#, .contains(pattern: "brown")),
            (#"{"type":"containsCaseInsensitive","pattern":"BROWN"}"#, .containsCaseInsensitive(pattern: "BROWN")),
            (#"{"type":"tool","parameter":"a","value":1}"#, .tool(parameter: "a", value: 1)),
            (#"{"pattern":"Hello","caseInsensitive":true}"#, .matchCaseInsensitive(pattern: "Hello")),
            (#"{"pattern":"\\d+","regex":true}"#, .matchRegularExpression(pattern: #"\d+"#)), (#""open""#, .open),
        ]
        for (json, expected) in payloads { #expect(try decoder.decode(Verifier.self, from: Data(json.utf8)) == expected) }
    }

    private static let toolCases: [(args: String, parameter: String, value: AnyCodingValue, shouldPass: Bool)] = [
        (#"{"url":"https://a.com/b"}"#, "url", .string("https://a.com/b"), true),
        (#"{"on":true}"#, "on", .bool(true), true), (#"{"on":false}"#, "on", .bool(false), true),
        (#"{"tags":["x","y"]}"#, "tags", .array([.string("x"), .string("y")]), true),
        (#"{"q":"say \"hi\""}"#, "q", .string(#"say "hi""#), true),
        (#"{"n":5}"#, "n", .double(5), true), (#"{"n":1.5}"#, "n", .double(1.5), true),
        (#"{"n":"5"}"#, "n", .int(5), true), (#"{"n":5}"#, "n", .string("5"), true), (#"{"on":"true"}"#, "on", .bool(true), true),
        (#"{"url":"https://a.com/c"}"#, "url", .string("https://a.com/b"), false),
        (#"{"on":false}"#, "on", .bool(true), false), (#"{"tags":["x"]}"#, "tags", .array([.string("x"), .string("y")]), false),
        (#"{"n":6}"#, "n", .int(5), false), (#"{"other":5}"#, "n", .int(5), false),
    ]

    @Test(arguments: Self.toolCases)
    func toolVerifier_argumentMatching(sample: (args: String, parameter: String, value: AnyCodingValue, shouldPass: Bool)) {
        let outcome = verify(tools: [ToolRequest(id: "call_1", name: "open", args: sample.args)], verifiers: [.tool(parameter: sample.parameter, value: sample.value)])
        #expect(outcome == (sample.shouldPass ? .pass : .fail))
    }

    @Test
    func toolSchemas_bundledShorthandAndCompleteSerializeAsObjects() throws {
        let reps = EvaluationManifest.Suite.toolCalling.cases.flatMap { $0.content.compactMap { $0.type == .toolDefinition ? $0.toolRepresentation : nil } }
        #expect(!reps.isEmpty)
        for rep in reps {
            let tool = ChatRequestBody.Tool.function(name: rep.name, description: rep.description, parameters: rep.requestParameters, strict: false)
            let root = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(tool)) as? [String: Any])
            let params = try #require((root["function"] as? [String: Any])?["parameters"] as? [String: Any])
            #expect(params["type"] as? String == "object" && params["properties"] is [String: Any])
        }

        let shorthand = ToolRep(name: "forecast", description: "Get a forecast.", parameters: ["city": "string", "days": "integer"])
        guard case let .object(properties)? = shorthand.requestParameters["properties"],
              case let .object(city)? = properties["city"], case let .object(days)? = properties["days"]
        else {
            Issue.record("Expected object schema for shorthand parameters.")
            return
        }
        #expect(shorthand.requestParameters["type"] == "object" && shorthand.requestParameters["required"] == ["city", "days"])
        #expect(city["type"] == "string" && days["type"] == "integer")

        let complete: [String: AnyCodingValue] = ["type": "object", "properties": ["city": ["type": "string"]], "required": ["city"]]
        #expect(ToolRep(name: "forecast", description: "Get a forecast.", parameters: complete).requestParameters == complete)
    }
}
