import ChatClientKit
import ConfigurableKit
import Foundation

struct ModelToolSet: @unchecked Sendable {
    struct Call {
        let tool: any ModelTool
        let arguments: ModelToolArguments
        let reason: String?
        let argumentOrder: [String]
    }

    private struct Entry {
        let tool: any ModelTool
        let definition: ChatRequestBody.Tool
        let carriesReason: Bool
        /// For built-in `ConfigurableModelTool` tools, the parameters declared `required`, so `resolve` drops `NSNull`
        /// entries sent for optional parameters under strict schemas (matching `MCPTool.callArguments`).
        let builtInRequiredKeys: Set<String>?
    }

    private let entries: [Entry]
    static let empty = ModelToolSet(tools: [])

    init(tools: [any ModelTool]) {
        entries = tools.map { tool in
            let added = ModelToolReason.adding(to: tool.definition)
            let requiredKeys = (tool as? any ConfigurableModelTool).map { Set($0.parameters.filter(\.required).map(\.name)) }
            return Entry(tool: tool, definition: added ?? tool.definition, carriesReason: added != nil, builtInRequiredKeys: requiredKeys)
        }
    }

    var isEmpty: Bool { entries.isEmpty }
    var definitions: [ChatRequestBody.Tool]? { entries.isEmpty ? nil : entries.map(\.definition) }
    /// Each tool with the definition the request sends for it, in `definitions` order.
    var toolDefinitions: [(tool: any ModelTool, definition: ChatRequestBody.Tool)] { entries.map { ($0.tool, $0.definition) } }
    func definition(named name: String) -> ChatRequestBody.Tool? { entry(named: name)?.definition }
    func resolve(_ request: ToolRequest) -> Call? {
        guard let entry = entry(named: request.name) else { return nil }
        let split = entry.carriesReason ? ModelToolReason.split(request.args) : (arguments: request.args, reason: nil)
        let arguments = entry.builtInRequiredKeys.map { Self.strippingOptionalNulls(from: split.arguments, requiredKeys: $0) } ?? split.arguments
        return Call(
            tool: entry.tool, arguments: .init(json: arguments), reason: split.reason,
            argumentOrder: ModelToolArgumentOrder.order(schema: entry.tool.argumentOrder, arguments: request.args),
        )
    }

    private static func strippingOptionalNulls(from json: String, requiredKeys: Set<String>) -> String {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] else { return json }
        let filtered = object.filter { !($0.value is NSNull) || requiredKeys.contains($0.key) }
        guard filtered.count != object.count else { return json }
        return (try? JSONSerialization.data(withJSONObject: filtered, options: [.sortedKeys]))
            .flatMap { String(data: $0, encoding: .utf8) } ?? json
    }
    private func entry(named name: String) -> Entry? {
        entries.first { $0.tool.functionName == name } ?? entries.first { $0.tool.functionName.lowercased() == name.lowercased() }
    }
}

enum ModelToolReason {
    static let key = "reason"

    private static let parameter: AnyCodingValue = .object([
        "type": .string("string"),
        "description": .string("A few words on why you are making this call, shown to the user, e.g. \"Check tomorrow's schedule\". Write it in the user's language."),
    ])

    static func adding(to definition: ChatRequestBody.Tool) -> ChatRequestBody.Tool? {
        guard case let .function(name, description, parameters, strict) = definition else { return nil }
        var schema = parameters ?? ["type": .string("object"), "properties": .object([:]), "additionalProperties": .bool(false)]
        var properties: [String: AnyCodingValue] = if case let .object(existing)? = schema["properties"] { existing } else { [:] }
        guard properties[key] == nil else { return nil }
        properties[key] = parameter
        schema["properties"] = .object(properties)
        let required: [AnyCodingValue] = if case let .array(existing)? = schema["required"] { existing } else { [] }
        schema["required"] = .array(required + [.string(key)])
        return .function(name: name, description: description, parameters: schema, strict: strict)
    }

    static func split(_ json: String) -> (arguments: String, reason: String?) {
        guard var object = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any],
              let value = object.removeValue(forKey: key)
        else { return (json, nil) }
        let arguments = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]))
            .flatMap { String(data: $0, encoding: .utf8) } ?? json
        return (arguments, (value as? String)?.nilIfEmpty)
    }

    static func reason(in json: String) -> String? {
        (((try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any])?[key] as? String)?.nilIfEmpty
    }
}

enum ModelToolAuthorization {
    private static let requiresConfirmationKey = "wiki.qaq.ModelTools.RequiresConfirmation"
    static let legacySkipConfirmationKey = "ModelToolsManager.skipConfirmation"

    static var requiresConfirmation: Bool {
        get { ConfigurableKit.value(forKey: requiresConfirmationKey) ?? true }
        set { ConfigurableKit.set(value: newValue, forKey: requiresConfirmationKey) }
    }

    static let configurableObject = ConfigurableObject(
        icon: "hand.raised", title: "Require Confirmation",
        explain: "Asks before tools use your calendar, reminders, or location, before tools from MCP servers run, and before Advanced Features runs.",
        key: requiresConfirmationKey, defaultValue: true, annotation: .toggle,
    )

    static func needsApproval(_ tool: any ModelTool) -> Bool { requiresConfirmation && tool.access != .general }

    static func migrateLegacySetting(_ defaults: UserDefaults = .standard) {
        guard defaults.object(forKey: legacySkipConfirmationKey) != nil else { return }
        if defaults.bool(forKey: legacySkipConfirmationKey) { requiresConfirmation = false }
        defaults.removeObject(forKey: legacySkipConfirmationKey)
    }
}

enum ModelToolArgumentOrder {
    static func order(schema: [String], arguments json: String) -> [String] {
        var seen = Set(schema)
        return schema + keys(in: json).filter { seen.insert($0).inserted }
    }

    static func keys(in json: String) -> [String] {
        var scanner = Scanner(bytes: Array(json.utf8))
        guard scanner.take(UInt8(ascii: "{")) else { return [] }
        if scanner.take(UInt8(ascii: "}")) { return [] }
        var keys: [String] = []
        repeat {
            guard let key = scanner.string(), scanner.take(UInt8(ascii: ":")), scanner.skipValue() else { return [] }
            if !keys.contains(key) { keys.append(key) }
        } while scanner.take(UInt8(ascii: ","))
        return scanner.take(UInt8(ascii: "}")) ? keys : []
    }

    private struct Scanner {
        let bytes: [UInt8]
        var index = 0

        mutating func take(_ byte: UInt8) -> Bool {
            skipWhitespace()
            guard index < bytes.count, bytes[index] == byte else { return false }
            index += 1
            return true
        }
        mutating func string() -> String? {
            skipWhitespace()
            let start = index
            guard skipString() else { return nil }
            return (try? JSONSerialization.jsonObject(with: Data(bytes[start ..< index]), options: [.fragmentsAllowed])) as? String
        }
        mutating func skipValue() -> Bool {
            skipWhitespace()
            var depth = 0
            while index < bytes.count {
                switch bytes[index] {
                case UInt8(ascii: "\""): guard skipString() else { return false }
                case UInt8(ascii: "{"), UInt8(ascii: "["):
                    depth += 1
                    index += 1
                case UInt8(ascii: "}"), UInt8(ascii: "]"):
                    if depth == 0 { return true }
                    depth -= 1
                    index += 1
                case UInt8(ascii: ",") where depth == 0: return true
                default: index += 1
                }
            }
            return depth == 0
        }
        private mutating func skipString() -> Bool {
            guard index < bytes.count, bytes[index] == UInt8(ascii: "\"") else { return false }
            index += 1
            while index < bytes.count {
                let byte = bytes[index]
                index += byte == UInt8(ascii: "\\") ? 2 : 1
                if byte == UInt8(ascii: "\"") { return true }
            }
            return false
        }
        private mutating func skipWhitespace() {
            while index < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[index]) { index += 1 }
        }
    }
}
