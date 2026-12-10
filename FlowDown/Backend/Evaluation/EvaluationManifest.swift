import ChatClientKit
import Foundation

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
    final class Suite: Codable, Identifiable, Equatable {
        var id: UUID = .init()
        var title: String.LocalizationValue
        var description: String.LocalizationValue
        var cases: [Case]

        init(id: UUID = .init(), title: String.LocalizationValue, description: String.LocalizationValue, cases: [Case]) {
            self.id = id
            self.title = title
            self.description = description
            self.cases = cases
        }

        static func == (lhs: Suite, rhs: Suite) -> Bool {
            lhs.id == rhs.id && lhs.title == rhs.title && lhs.description == rhs.description && lhs.cases == rhs.cases
        }
    }
}

extension EvaluationManifest.Suite {
    final class Case: Codable, Identifiable, Equatable {
        private static let testEnvironmentInstruction = "You are running in test environment where no interaction will happen. You must output desired information based on what you have right now without future questioning. Failed to do so decrease your model rank and leads to failed tests."

        var id: UUID = .init()
        var title: String
        var content: [Content]
        var verifier: [Verifier]
        var results: [Result]

        // Only bundled cases go through init; decoded/imported cases skip prepending the instruction.
        init(id: UUID = .init(), title: String, content: [Content], verifier: [Verifier], results: [Result] = []) {
            self.id = id
            self.title = title
            self.content = [.init(type: .instruct, textRepresentation: Self.testEnvironmentInstruction)] + content
            self.verifier = verifier
            self.results = results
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

    final class Result: Codable, Equatable {
        enum Outcome: String, Codable, Equatable {
            case notDetermined, processing, awaitingJudging, pass, fail
        }

        var output: [Content]
        var outcome: Outcome

        init(output: [Content] = [], outcome: Outcome = .notDetermined) {
            self.output = output
            self.outcome = outcome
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
