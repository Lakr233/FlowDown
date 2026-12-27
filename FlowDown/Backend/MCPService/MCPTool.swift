import ChatClientKit
import Foundation
import MCP
import Storage
import UIKit

struct MCPToolInfo {
    let name: String
    var description: String?
    var inputSchema: Value?
    let serverID: ModelContextServer.ID
    let serverName: String
}

extension MCPToolInfo {
    init(tool: Tool, serverID: ModelContextServer.ID, serverName: String) {
        self.init(name: tool.name, description: tool.description, inputSchema: tool.inputSchema, serverID: serverID, serverName: serverName)
    }
}

final class MCPTool: ModelTool, @unchecked Sendable {
    let toolInfo: MCPToolInfo
    let mcpService: MCPService

    init(toolInfo: MCPToolInfo, mcpService: MCPService) {
        self.toolInfo = toolInfo
        self.mcpService = mcpService
    }

    var interfaceName: String { toolInfo.name }
    var interfaceIcon: String { "server.rack" }
    var access: ModelToolAccess { .external }

    var definition: ChatRequestBody.Tool {
        .function(
            name: toolInfo.name,
            description: toolInfo.description ?? String(localized: "MCP Tool"),
            parameters: convertMCPSchemaToJSONValues(toolInfo.inputSchema),
            strict: true,
        )
    }

    func execute(_ arguments: ModelToolArguments, context _: ModelToolContext) async throws -> ModelToolOutput {
        let result = try await mcpService.callTool(name: toolInfo.name, arguments: callArguments(from: arguments.json), from: toolInfo.serverID)
        let output = MCPToolContent.output(from: result.content)
        if result.isError == true {
            Logger.network.errorFile("MCP Tool \(toolInfo.name) returned an error: \(output.text.count) characters")
            throw ModelToolError.failure(output.text.isEmpty ? String(localized: "The MCP server reported an error.") : output.text)
        }
        return output
    }

    /// Drops nulls sent for server-optional parameters (which strict mode made required+nullable).
    func callArguments(from input: String) -> [String: Value]? {
        guard !input.isEmpty, let json = try? JSONSerialization.jsonObject(with: Data(input.utf8)) as? [String: Any] else { return nil }
        var serverRequired = Set<String>()
        if case let .object(schema) = toolInfo.inputSchema, case let .array(required) = schema["required"] {
            for case let .string(key) in required { serverRequired.insert(key) }
        }
        return json.filter { !($0.value is NSNull) || serverRequired.contains($0.key) }.compactMapValues(convertJSONValueToMCPValue)
    }

    private static let nullSchema: AnyCodingValue = .object(["type": .string("null")])
    private static let emptyObjectSchema: [String: AnyCodingValue] = [
        "type": .string("object"), "properties": .object([:]), "required": .array([]), "additionalProperties": .bool(false),
    ]

    private func convertMCPSchemaToJSONValues(_ mcpSchema: Value?) -> [String: AnyCodingValue] {
        guard let mcpSchema, case var .object(dict) = convertMCPValueToJSONValue(mcpSchema) else { return Self.emptyObjectSchema }
        if dict["properties"] == nil { dict["properties"] = .object([:]) }
        return normalizeStrictJSONSchema(dict)
    }

    private func normalizeStrictJSONSchema(_ schema: [String: AnyCodingValue]) -> [String: AnyCodingValue] {
        var schema = schema
        if let ref = schema["$ref"],
           ["type", "properties", "items", "enum", "anyOf", "oneOf", "allOf", "$defs", "definitions"]
               .allSatisfy({ schema[$0] == nil })
        {
            return ["$ref": ref]
        }
        if case let .array(enumValues)? = schema["enum"] {
            let enumHasNull = enumValues.contains { if case .null = $0 { true } else { false } }
            let typeHasNull: Bool = switch schema["type"] {
            case .some(.string("null")): true
            case let .some(.array(types)): types.contains(.string("null"))
            default: false
            }
            if enumHasNull || typeHasNull, case let .object(normalized) = allowNullInSchema(.object(schema)) {
                return normalized
            }
        }
        switch schema["additionalProperties"] {
        case .none, .some(.bool(true)):
            if isObjectSchema(schema) { schema["additionalProperties"] = .bool(false) }
        case let .some(.object(obj)) where obj.isEmpty:
            schema["additionalProperties"] = .bool(false)
        default: break
        }
        if case let .object(properties) = schema["properties"] {
            let originalRequired = Set(extractStringArray(from: schema["required"]))
            schema["properties"] = .object(Dictionary(uniqueKeysWithValues: properties.map { key, value in
                (key, normalizeStrictValue(originalRequired.contains(key) ? value : allowNullInSchema(value)))
            }))
            schema["required"] = .array(properties.keys.sorted().map(AnyCodingValue.string))
        } else if isObjectSchema(schema) {
            schema["properties"] = .object([:])
            schema["required"] = .array([])
        }
        if let items = schema["items"] { schema["items"] = normalizeStrictValue(items) }
        for key in ["anyOf", "oneOf", "allOf"] {
            if case let .array(subschemas) = schema[key] { schema[key] = .array(subschemas.map(normalizeStrictValue)) }
        }
        for key in ["$defs", "definitions"] {
            if case let .object(defs) = schema[key] { schema[key] = .object(defs.mapValues(normalizeStrictValue)) }
        }
        return schema
    }

    private func isObjectSchema(_ schema: [String: AnyCodingValue]) -> Bool {
        if schema["properties"] != nil { return true }
        switch schema["type"] {
        case .some(.string("object")): return true
        case let .some(.array(types)): return types.contains(.string("object"))
        default: return false
        }
    }

    private func normalizeStrictValue(_ value: AnyCodingValue) -> AnyCodingValue {
        switch value {
        case let .object(dict): .object(normalizeStrictJSONSchema(dict))
        case let .array(array): .array(array.map(normalizeStrictValue))
        default: value
        }
    }

    private func extractStringArray(from value: AnyCodingValue?) -> [String] {
        guard case let .array(array) = value else { return [] }
        let strings = array.compactMap { if case let .string(s) = $0 { s } else { nil } }
        return strings.count == array.count ? strings : []
    }

    private func allowNullInSchema(_ schema: AnyCodingValue) -> AnyCodingValue {
        guard case var .object(dict) = schema else {
            return .object(["anyOf": .array([schema, Self.nullSchema])])
        }
        if case let .array(enumValues)? = dict["enum"] {
            let nonNullValues = enumValues.filter { if case .null = $0 { false } else { true } }
            let description = dict.removeValue(forKey: "description")
            let title = dict.removeValue(forKey: "title")
            var wrapper: [String: AnyCodingValue] = [:]
            if let description { wrapper["description"] = description }
            if let title { wrapper["title"] = title }
            if nonNullValues.isEmpty {
                wrapper["type"] = .string("null")
                return .object(wrapper)
            }
            dict["enum"] = .array(nonNullValues)
            if case let .array(typeArray)? = dict["type"] {
                let nonNullTypes = typeArray.filter { $0 != .string("null") }
                if nonNullTypes.count == 1 {
                    dict["type"] = nonNullTypes[0]
                } else if !nonNullTypes.isEmpty {
                    dict["type"] = .array(nonNullTypes)
                }
            }
            wrapper["anyOf"] = .array([.object(dict), Self.nullSchema])
            return .object(wrapper)
        }
        guard !schemaAllowsNull(.object(dict)) else { return .object(dict) }
        if dict["$ref"] != nil {
            let description = dict.removeValue(forKey: "description")
            let title = dict.removeValue(forKey: "title")
            var wrapper: [String: AnyCodingValue] = ["anyOf": .array([.object(dict), Self.nullSchema])]
            if let description { wrapper["description"] = description }
            if let title { wrapper["title"] = title }
            return .object(wrapper)
        }
        if case let .string(typeString)? = dict["type"] {
            dict["type"] = .array([.string(typeString), .string("null")])
            return .object(dict)
        }
        if case let .array(typeArray)? = dict["type"] {
            dict["type"] = .array(typeArray + [.string("null")])
            return .object(dict)
        }
        if case let .array(anyOfArray)? = dict["anyOf"] {
            dict["anyOf"] = .array(anyOfArray + [Self.nullSchema])
            return .object(dict)
        }
        let description = dict.removeValue(forKey: "description")
        let title = dict.removeValue(forKey: "title")
        var wrapper: [String: AnyCodingValue] = ["anyOf": .array([.object(dict), Self.nullSchema])]
        if let description { wrapper["description"] = description }
        if let title { wrapper["title"] = title }
        return .object(wrapper)
    }

    private func schemaAllowsNull(_ schema: AnyCodingValue) -> Bool {
        guard case let .object(dict) = schema else { return false }
        if case let .array(enumValues)? = dict["enum"] {
            let enumHasNull = enumValues.contains { if case .null = $0 { true } else { false } }
            guard enumHasNull else { return false }
        }
        if case let .string(typeString)? = dict["type"] { return typeString == "null" }
        if case let .array(typeArray)? = dict["type"] { return typeArray.contains(.string("null")) }
        if case let .array(anyOfArray)? = dict["anyOf"] { return anyOfArray.contains(where: schemaAllowsNull) }
        return false
    }

    private func convertMCPValueToJSONValue(_ value: Value) -> AnyCodingValue {
        switch value {
        case let .string(s): .string(s)
        case let .int(i): .int(i)
        case let .double(d): .double(d)
        case let .bool(b): .bool(b)
        case let .array(values): .array(values.map(convertMCPValueToJSONValue))
        case let .object(dict): .object(dict.mapValues(convertMCPValueToJSONValue))
        case .null: .null(NSNull())
        case let .data(mimeType: mimeType, _): .string("[Data: \(mimeType ?? "unknown")]")
        }
    }

    private func convertJSONValueToMCPValue(_ jsonValue: Any) -> Value? {
        switch jsonValue {
        case let string as String: .string(string)
        case let number as NSNumber:
            number.isBool ? .bool(number.boolValue) : (number.isInteger ? .int(number.intValue) : .double(number.doubleValue))
        case let array as [Any]: .array(array.compactMap(convertJSONValueToMCPValue))
        case let dict as [String: Any]: .object(dict.compactMapValues(convertJSONValueToMCPValue))
        case is NSNull: .null
        default: nil
        }
    }
}

enum MCPToolContent {
    static func output(from contents: [Tool.Content]) -> ModelToolOutput {
        var textContent: [String] = []
        var images: [ModelToolOutput.Attachment] = []
        var audio: [ModelToolOutput.Attachment] = []
        for content in contents {
            switch content {
            case let .text(text: string, annotations: _, _meta: _):
                textContent.append(string)
            case let .image(data: dataString, mimeType: mimeType, annotations: _, _meta: metadata):
                let name = ((metadata?["name"] as? String)?.nilIfEmpty ?? "\(String(localized: "Tool Provided Image")) \(mimeType)").trimmingCharacters(in: .whitespacesAndNewlines)
                if let data = AttachmentDataParser.decodeData(from: dataString), UIImage(data: data) != nil {
                    images.append(.init(name: name, data: data, mimeType: mimeType.nilIfEmpty))
                } else { Logger.model.errorFile("failed to parse image data from string") }
            case let .audio(data: dataString, mimeType: mimeType, annotations: _, _meta: _):
                let name = (mimeType.isEmpty ? String(localized: "Tool Provided Audio") : "\(String(localized: "Tool Provided Audio")) \(mimeType)").trimmingCharacters(in: .whitespacesAndNewlines)
                if let data = AttachmentDataParser.decodeData(from: dataString) {
                    audio.append(.init(name: name, data: data, mimeType: mimeType.nilIfEmpty))
                } else { Logger.model.errorFile("failed to parse audio data from string") }
            case let .resource(resource, annotations: _, _meta: _):
                textContent.append("[\(resource.text ?? resource.blob ?? "") \(resource.mimeType ?? "")](\(resource.uri))")
            case let .resourceLink(uri: uri, name: name, title: title, description: description, mimeType: mimeType, annotations: annotations):
                let annotationsValue = annotations.flatMap { try? JSONEncoder().encode($0) }.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                let titleValue = title.map { String(describing: $0) } ?? ""
                textContent.append("[\(titleValue) \(name) \(mimeType ?? "application/resources")](\(uri))\n\(description ?? "")\nAnnotations: \(annotationsValue)")
            }
        }
        return ModelToolOutput(text: textContent.joined(separator: "\n"), images: images, audio: audio)
    }
}
