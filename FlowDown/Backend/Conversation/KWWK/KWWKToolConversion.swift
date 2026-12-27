import ChatClientKit
import Foundation
import KWWKAI
import Storage

/// FlowDown's JSON values and tool definitions in kwwk's types.
enum KWWKToolConversion {
    /// A stored JSON value as kwwk's `JSONValue`: integers stay integers, fractions stay fractions.
    static func jsonValue(_ value: ConversationJSON) -> JSONValue {
        switch value {
        case .null: .null
        case let .bool(flag): .bool(flag)
        case let .int(number): .int(Int(number))
        case let .double(number): .double(number)
        case let .string(text): .string(text)
        case let .array(items): .array(items.map { jsonValue($0) })
        case let .object(members): .object(members.mapValues { jsonValue($0) })
        }
    }

    /// A ChatClientKit value (tool schemas, extra fields) as kwwk's `JSONValue`.
    static func jsonValue(_ value: AnyCodingValue) -> JSONValue {
        switch value {
        case .null: .null
        case let .bool(flag): .bool(flag)
        case let .int(number): .int(number)
        case let .double(number): .double(number)
        case let .string(text): .string(text)
        case let .array(items): .array(items.map { jsonValue($0) })
        case let .object(members): .object(members.mapValues { jsonValue($0) })
        }
    }

    /// FlowDown's tool definitions as kwwk tools: the name, the description (kwwk's is not optional, so a missing one is
    /// sent as "") and the parameters schema as sent today. kwwk's `Tool` has no `strict`: the provider writes `strict`
    /// (see `KWWKModelFactory`), and `strictToolNames` keeps which tools FlowDown sends strict.
    static func tools(from definitions: [ChatRequestBody.Tool]) -> [KWWKAI.Tool] {
        definitions.map { definition in
            switch definition {
            case let .function(name, description, parameters, _):
                KWWKAI.Tool(name: name, description: description ?? "", parameters: .object((parameters ?? [:]).mapValues { jsonValue($0) }))
            }
        }
    }

    /// The tools FlowDown sends with `strict: true` (MCP tools, `MCPTool.definition`). Only these tools are marked strict
    /// by `KWWKRequestRewrite`; built-in tools keep `strict: false`.
    static func strictToolNames(in definitions: [ChatRequestBody.Tool]) -> Set<String> {
        Set(definitions.compactMap { definition in
            switch definition {
            case let .function(name, _, _, strict): strict == true ? name : nil
            }
        })
    }

    /// A tool of a system record's `toolsAdded` (pi's `Tool`: name, description, parameters).
    static func tool(fromRecord record: ConversationJSON) -> KWWKAI.Tool? {
        guard let name = record["name"]?.stringValue, !name.isEmpty else { return nil }
        let parameters = record["parameters"].map { jsonValue($0) } ?? .object([:])
        return KWWKAI.Tool(name: name, description: record["description"]?.stringValue ?? "", parameters: parameters)
    }

    /// A tool as a system record's `toolsAdded` holds it, which `tool(fromRecord:)` reads back.
    static func record(of tool: KWWKAI.Tool) -> ConversationJSON {
        .object(["name": .string(tool.name), "description": .string(tool.description), "parameters": conversationJSON(tool.parameters)])
    }

    /// kwwk's `JSONValue` as a stored JSON value: integers stay integers, fractions stay fractions.
    static func conversationJSON(_ value: JSONValue) -> ConversationJSON {
        switch value {
        case .null: .null
        case let .bool(flag): .bool(flag)
        case let .int(number): .int(Int64(number))
        case let .double(number): .double(number)
        case let .string(text): .string(text)
        case let .array(items): .array(items.map { conversationJSON($0) })
        case let .object(members): .object(members.mapValues { conversationJSON($0) })
        }
    }
}
