import ChatClientKit
import Foundation
import os

struct EvaluationManifest: Codable {
    var title: String.LocalizationValue
    var description: String.LocalizationValue
    var suites: [Suite]

    static var baseCapabilities: EvaluationManifest {
        EvaluationManifest(title: "Base Capabilities", description: "Fundamental capabilities including instruction following and tool usage.", suites: [.instructionFollowing, .toolCalling])
    }

    static var programming: EvaluationManifest {
        EvaluationManifest(title: "Programming", description: "Code generation capabilities across multiple languages.", suites: [.programmingC, .programmingPython, .programmingGo, .programmingSwift, .programmingWeb, .programmingRust])
    }

    static var all: [EvaluationManifest] { [baseCapabilities, programming] }
}

extension EvaluationManifest {
    final class Suite: Codable, Identifiable, Equatable, @unchecked Sendable {
        private let lock = OSAllocatedUnfairLock()
        private var _cases: [Case]

        var id: UUID = .init()
        var title: String.LocalizationValue
        var description: String.LocalizationValue
        var cases: [Case] {
            get { lock.withLock { _cases } }
            set { lock.withLock { _cases = newValue } }
        }

        private enum CodingKeys: String, CodingKey {
            case id, title, description, cases
        }

        init(id: UUID = .init(), title: String.LocalizationValue, description: String.LocalizationValue, cases: [Case]) {
            self.id = id
            self.title = title
            self.description = description
            _cases = cases
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
            title = try container.decode(String.LocalizationValue.self, forKey: .title)
            description = try container.decode(String.LocalizationValue.self, forKey: .description)
            _cases = try container.decode([Case].self, forKey: .cases)
        }

        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(id, forKey: .id)
            try container.encode(title, forKey: .title)
            try container.encode(description, forKey: .description)
            try container.encode(cases, forKey: .cases)
        }

        static func == (lhs: Suite, rhs: Suite) -> Bool {
            lhs.id == rhs.id && lhs.title == rhs.title && lhs.description == rhs.description && lhs.cases == rhs.cases
        }
    }
}

extension EvaluationManifest.Suite {
    final class Case: Codable, Identifiable, Equatable, @unchecked Sendable {
        private static let testEnvironmentInstruction = "You are running in test environment where no interaction will happen. You must output desired information based on what you have right now without future questioning. Failed to do so decrease your model rank and leads to failed tests."

        private let lock = OSAllocatedUnfairLock()
        private var _results: [Result]

        var id: UUID = .init()
        var title: String
        var content: [Content]
        var verifier: [Verifier]
        var results: [Result] {
            get { lock.withLock { _results } }
            set { lock.withLock { _results = newValue } }
        }

        private enum CodingKeys: String, CodingKey {
            case id, title, content, verifier, results
        }

        // Only bundled cases go through init; decoded/imported cases skip prepending the instruction.
        init(id: UUID = .init(), title: String, content: [Content], verifier: [Verifier], results: [Result] = []) {
            self.id = id
            self.title = title
            self.content = [.init(type: .instruct, textRepresentation: Self.testEnvironmentInstruction)] + content
            self.verifier = verifier
            _results = results
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
            title = try container.decode(String.self, forKey: .title)
            content = try container.decode([Content].self, forKey: .content)
            verifier = try container.decode([Verifier].self, forKey: .verifier)
            _results = try container.decode([Result].self, forKey: .results)
        }

        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(id, forKey: .id)
            try container.encode(title, forKey: .title)
            try container.encode(content, forKey: .content)
            try container.encode(verifier, forKey: .verifier)
            try container.encode(results, forKey: .results)
        }

        static func == (lhs: Case, rhs: Case) -> Bool {
            lhs.id == rhs.id && lhs.title == rhs.title && lhs.content == rhs.content && lhs.verifier == rhs.verifier && lhs.results == rhs.results
        }

        static func match(_ title: String, _ prompt: String, _ pattern: String, caseInsensitive: Bool = false) -> Case {
            Case(title: title, content: [.init(type: .request, textRepresentation: prompt)], verifier: [caseInsensitive ? .matchCaseInsensitive(pattern: pattern) : .match(pattern: pattern)])
        }

        static func contains(_ title: String, _ prompt: String, _ patterns: String...) -> Case {
            Case(title: title, content: [.init(type: .request, textRepresentation: prompt)], verifier: patterns.map { .contains(pattern: $0) })
        }

        static func tool(_ title: String, _ name: String, _ description: String, params: [String: AnyCodingValue], prompt: String, expected: [Verifier]) -> Case {
            Case(
                title: title,
                content: [.init(type: .toolDefinition, toolRepresentation: .init(name: name, description: description, parameters: params)), .init(type: .request, textRepresentation: prompt)],
                verifier: expected,
            )
        }
    }
}

extension EvaluationManifest.Suite.Case {
    enum ContentType: String, Codable, Equatable, Hashable {
        case instruct, request, reasoning, reply, toolDefinition, toolRequest, toolResponse
    }

    struct Content: Codable, Equatable {
        var type: ContentType
        var textRepresentation: String? = nil
        var toolRepresentation: ToolRepresentation? = nil
        var imageRepresentation: Data? = nil
        var audioRepresentation: Data? = nil
    }

    struct ToolRepresentation: Codable, Equatable {
        let name: String
        let description: String
        let parameters: [String: AnyCodingValue]

        var requestParameters: [String: AnyCodingValue] {
            if parameters["type"] == "object" { return parameters }
            let properties = parameters.mapValues { value -> AnyCodingValue in
                if case let .string(type) = value { return .object(["type": .string(type)]) }
                return value
            }
            var schema: [String: AnyCodingValue] = ["type": "object", "properties": .object(properties)]
            if !properties.isEmpty { schema["required"] = .array(properties.keys.sorted().map(AnyCodingValue.string)) }
            return schema
        }
    }

    final class Result: Codable, Equatable, @unchecked Sendable {
        enum Outcome: String, Codable, Equatable {
            case notDetermined, processing, awaitingJudging, pass, fail
        }

        private let lock = OSAllocatedUnfairLock()
        private var _output: [Content]
        private var _outcome: Outcome

        var output: [Content] {
            get { lock.withLock { _output } }
            set { lock.withLock { _output = newValue } }
        }

        var outcome: Outcome {
            get { lock.withLock { _outcome } }
            set { lock.withLock { _outcome = newValue } }
        }

        private enum CodingKeys: String, CodingKey {
            case output, outcome
        }

        init(output: [Content] = [], outcome: Outcome = .notDetermined) {
            _output = output
            _outcome = outcome
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            _output = try container.decode([Content].self, forKey: .output)
            _outcome = try container.decode(Outcome.self, forKey: .outcome)
        }

        func encode(to encoder: any Encoder) throws {
            let snapshot = lock.withLock { (_output, _outcome) }
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(snapshot.0, forKey: .output)
            try container.encode(snapshot.1, forKey: .outcome)
        }

        static func == (lhs: Result, rhs: Result) -> Bool {
            lhs.outcome == rhs.outcome && lhs.output == rhs.output
        }
    }
}

struct EvaluationOptions: Codable {
    struct Options: Codable {
        var maxConcurrentRequests: Int = 8
        var shots: Int = 2
    }

    let modelIdentifier: ModelManager.ModelIdentifier
    var manifesets: [EvaluationManifest] = EvaluationManifest.all
    var excludedSuites: [EvaluationManifest.Suite.ID] = []
    var excludedCases: [EvaluationManifest.Suite.Case.ID] = []
    var options: Options = .init()

    func createFinalManifest() -> [EvaluationManifest] {
        let excludedSuiteIDs = Set(excludedSuites)
        let excludedCaseIDs = Set(excludedCases)
        return manifesets.compactMap { manifest -> EvaluationManifest? in
            let suites = manifest.suites.compactMap { suite -> EvaluationManifest.Suite? in
                guard !excludedSuiteIDs.contains(suite.id) else { return nil }
                let cases = suite.cases.filter { !excludedCaseIDs.contains($0.id) }
                return cases.isEmpty ? nil : EvaluationManifest.Suite(id: suite.id, title: suite.title, description: suite.description, cases: cases)
            }
            return suites.isEmpty ? nil : EvaluationManifest(title: manifest.title, description: manifest.description, suites: suites)
        }
    }
}
