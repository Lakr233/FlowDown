import ChatClientKit
import Foundation

extension EvaluationManifest.Suite.Case {
    enum Verifier: Equatable, Codable {
        case open
        case match(pattern: String)
        case matchCaseInsensitive(pattern: String)
        case matchRegularExpression(pattern: String)
        case contains(pattern: String)
        case containsCaseInsensitive(pattern: String)
        case toolCalled(name: String)
        case tool(parameter: String, value: AnyCodingValue)

        private enum CodingKeys: String, CodingKey {
            case open, match, matchCaseInsensitive, matchRegularExpression, contains, containsCaseInsensitive, toolCalled, tool
            case type, kind, verifier, pattern, name, parameter, value
            case caseInsensitive, isCaseInsensitive, regex, regularExpression, isRegularExpression
        }

        private static var patternKinds: [(CodingKeys, (String) -> Self)] {
            [
                (.match, Self.match(pattern:)),
                (.matchCaseInsensitive, Self.matchCaseInsensitive(pattern:)),
                (.matchRegularExpression, Self.matchRegularExpression(pattern:)),
                (.contains, Self.contains(pattern:)),
                (.containsCaseInsensitive, Self.containsCaseInsensitive(pattern:)),
            ]
        }

        init(from decoder: Decoder) throws {
            if let single = try? decoder.singleValueContainer(), (try? single.decode(String.self)) == "open" {
                self = .open
                return
            }

            let container = try decoder.container(keyedBy: CodingKeys.self)

            func decodeString(_ key: CodingKeys, nestedKey: CodingKeys) -> String? {
                (try? container.nestedContainer(keyedBy: CodingKeys.self, forKey: key).decode(String.self, forKey: nestedKey))
                    ?? (try? container.decode(String.self, forKey: key))
            }

            func firstDecoded<T: Decodable>(_ type: T.Type, keys: [CodingKeys]) -> T? {
                keys.lazy.compactMap { try? container.decode(type, forKey: $0) }.first
            }

            func decodeToolPair(from box: KeyedDecodingContainer<CodingKeys>) -> (String, AnyCodingValue)? {
                guard let parameter = try? box.decode(String.self, forKey: .parameter),
                      let value = try? box.decode(AnyCodingValue.self, forKey: .value)
                else { return nil }
                return (parameter, value)
            }

            if container.contains(.open) {
                self = .open
                return
            }
            for (key, make) in Self.patternKinds where container.contains(key) {
                if let pattern = decodeString(key, nestedKey: .pattern) {
                    self = make(pattern)
                    return
                }
            }
            if container.contains(.toolCalled), let name = decodeString(.toolCalled, nestedKey: .name) {
                self = .toolCalled(name: name)
                return
            }
            if container.contains(.tool),
               let (parameter, value) = (try? container.nestedContainer(keyedBy: CodingKeys.self, forKey: .tool)).flatMap(decodeToolPair) ?? decodeToolPair(from: container)
            {
                self = .tool(parameter: parameter, value: value)
                return
            }

            if let rawType = firstDecoded(String.self, keys: [.type, .kind, .verifier]), let key = CodingKeys(rawValue: rawType) {
                switch key {
                case .open:
                    self = .open
                    return
                case .toolCalled:
                    self = .toolCalled(name: try container.decode(String.self, forKey: .name))
                    return
                case .tool:
                    self = .tool(parameter: try container.decode(String.self, forKey: .parameter), value: try container.decode(AnyCodingValue.self, forKey: .value))
                    return
                default:
                    if let (_, make) = Self.patternKinds.first(where: { $0.0 == key }) {
                        self = make(try container.decode(String.self, forKey: .pattern))
                        return
                    }
                }
            }

            if let pattern = try? container.decode(String.self, forKey: .pattern) {
                let isRegex = firstDecoded(Bool.self, keys: [.regex, .regularExpression, .isRegularExpression]) ?? false
                let isCaseInsensitive = firstDecoded(Bool.self, keys: [.caseInsensitive, .isCaseInsensitive]) ?? false
                self = isRegex ? .matchRegularExpression(pattern: pattern) : isCaseInsensitive ? .matchCaseInsensitive(pattern: pattern) : .match(pattern: pattern)
                return
            }

            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Unsupported verifier encoding (missing discriminator and legacy fields)"))
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)

            func encodeNested(_ key: CodingKeys, field: CodingKeys, value: String) throws {
                var nested = container.nestedContainer(keyedBy: CodingKeys.self, forKey: key)
                try nested.encode(value, forKey: field)
            }

            switch self {
            case .open: try container.encode([String: String](), forKey: .open)
            case let .match(pattern): try encodeNested(.match, field: .pattern, value: pattern)
            case let .matchCaseInsensitive(pattern): try encodeNested(.matchCaseInsensitive, field: .pattern, value: pattern)
            case let .matchRegularExpression(pattern): try encodeNested(.matchRegularExpression, field: .pattern, value: pattern)
            case let .contains(pattern): try encodeNested(.contains, field: .pattern, value: pattern)
            case let .containsCaseInsensitive(pattern): try encodeNested(.containsCaseInsensitive, field: .pattern, value: pattern)
            case let .toolCalled(name): try encodeNested(.toolCalled, field: .name, value: name)
            case let .tool(parameter, value):
                var nested = container.nestedContainer(keyedBy: CodingKeys.self, forKey: .tool)
                try nested.encode(parameter, forKey: .parameter)
                try nested.encode(value, forKey: .value)
            }
        }
    }
}
