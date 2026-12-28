import Foundation

/// The body of a Responses request as a subscription takes it. Both of FlowDown's clients write one for a server that takes
/// everything; here only the fields and items on the lists below go out, because the provider refuses a request with
/// anything else (https://developers.openai.com/siwc/token-sharing-open-source/preview-limitations).
enum SubscriptionRequestRewrite {
    static let fields: Set = [
        "model", "input", "instructions", "tools", "tool_choice", "parallel_tool_calls",
        "reasoning", "text", "include", "store", "stream", "prompt_cache_key",
    ]

    /// The provider takes functions only inside a namespace. The call that comes back names the function as FlowDown knows
    /// it, with the namespace beside it, so nothing has to be taken off again.
    static let namespace = "flowdown"
    static let namespaceDescription = "Tools of the FlowDown app."

    static func body(from data: Data) -> Data? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        return try? JSONSerialization.data(withJSONObject: body(from: root), options: [.sortedKeys, .withoutEscapingSlashes])
    }

    static func body(from root: [String: Any]) -> [String: Any] {
        var body = root.filter { fields.contains($0.key) && !($0.value is NSNull) }
        // Nothing is kept by the provider: each request brings the whole conversation.
        body["store"] = false
        body["stream"] = true

        var prompts = [root["instructions"] as? String ?? ""]
        body["input"] = input(from: root["input"], prompts: &prompts)
        let instructions = prompts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: "\n\n")
        if instructions.isEmpty { body.removeValue(forKey: "instructions") } else { body["instructions"] = instructions }

        let functions = (root["tools"] as? [[String: Any]] ?? [])
            .filter { $0["type"] as? String == "function" }
            .map(strictNormalizedFunction)
        guard !functions.isEmpty else {
            for field in ["tools", "tool_choice", "parallel_tool_calls"] { body.removeValue(forKey: field) }
            return body
        }
        body["tools"] = [["type": "namespace", "name": namespace, "description": namespaceDescription, "tools": functions] as [String: Any]]
        if let choice = root["tool_choice"] as? [String: Any] { body["tool_choice"] = toolChoice(choice, among: functions) }
        return body
    }

    // MARK: Strict Tool Schemas

    private static let allowedSchemaTypes: Set<String> = [
        "string", "number", "integer", "boolean", "object", "array", "null",
    ]

    private static let strippedSchemaKeywords: Set<String> = [
        "minimum", "maximum", "exclusiveMinimum", "exclusiveMaximum", "multipleOf",
        "minLength", "maxLength", "pattern", "format",
        "default",
        "minItems", "maxItems", "uniqueItems",
        "minProperties", "maxProperties", "propertyNames",
        "unevaluatedItems",
        "contains", "minContains", "maxContains",
        "examples", "$schema", "$id", "readOnly", "writeOnly", "deprecated",
    ]

    private static let unsupportedStrictKeywords: Set<String> = [
        "not", "oneOf", "if", "then", "else",
        "dependentSchemas", "dependentRequired", "dependencies", "prefixItems",
        "patternProperties", "additionalItems", "$dynamicRef", "$recursiveRef", "discriminator",
    ]

    private static let structuralKeywords: Set<String> = [
        "type", "properties", "required", "additionalProperties", "items", "enum", "anyOf", "$ref",
    ]

    private static let allowedStrictSchemaKeys: Set<String> = [
        "type", "properties", "required", "additionalProperties", "items",
        "enum", "anyOf", "$ref", "$defs", "definitions", "description", "title",
    ]

    private static var nullSchema: [String: Any] { ["type": "null"] }

    private static func sanitizedSchemaKeys(_ schema: [String: Any]) -> [String: Any] {
        var result: [String: Any] = [:]
        for (key, value) in schema where allowedStrictSchemaKeys.contains(key) {
            if key == "description" || key == "title" {
                guard value is String else { continue }
            }
            result[key] = value
        }
        return result
    }

    /// Normalizes a function tool's `parameters` into OpenAI's strict JSON Schema subset and sets `"strict": true`.
    /// If a third-party schema cannot be losslessly made strict, preserves the original parameters with `"strict": false`.
    private static func strictNormalizedFunction(_ function: [String: Any]) -> [String: Any] {
        var result = function
        guard let parameters = strictParameters(from: function["parameters"]) else {
            result["strict"] = false
            return result
        }
        result["parameters"] = parameters
        result["strict"] = true
        return result
    }

    private static func strictParameters(from value: Any?) -> [String: Any]? {
        if value == nil || value is NSNull {
            return ["type": "object", "properties": [String: Any](), "required": [String](), "additionalProperties": false]
        }
        guard let schema = value as? [String: Any] else { return nil }
        return normalizeSchemaNode(schema, isRoot: true)
    }

    private static func normalizeSchemaNode(_ raw: [String: Any], isRoot: Bool) -> [String: Any]? {
        for key in unsupportedStrictKeywords where raw[key] != nil { return nil }

        var schema = raw
        for key in strippedSchemaKeywords { schema.removeValue(forKey: key) }

        if let unevaluated = schema.removeValue(forKey: "unevaluatedProperties") {
            guard let number = unevaluated as? NSNumber, number.isBool, !number.boolValue else { return nil }
        }

        if let constValue = schema.removeValue(forKey: "const") {
            guard schema["enum"] == nil,
                  constValue is String || constValue is NSNumber || constValue is NSNull
            else { return nil }
            schema["enum"] = [constValue]
        }

        var wantsNullable = false
        if let nullableVal = schema.removeValue(forKey: "nullable") {
            guard let num = nullableVal as? NSNumber, num.isBool else { return nil }
            if num.boolValue {
                guard !isRoot else { return nil }
                wantsNullable = true
            }
        }

        func finalize(_ node: [String: Any], fallbackDescription: String? = nil, fallbackTitle: String? = nil) -> [String: Any]? {
            if wantsNullable {
                guard let nullable = makeNullable(node, fallbackDescription: fallbackDescription, fallbackTitle: fallbackTitle) else {
                    return nil
                }
                return sanitizedSchemaKeys(nullable)
            }
            if node["$ref"] != nil {
                guard let ref = node["$ref"] as? String, !ref.isEmpty else { return nil }
                return ["$ref": ref]
            }
            return sanitizedSchemaKeys(node)
        }

        if let allOfValue = schema.removeValue(forKey: "allOf") {
            guard !isRoot,
                  let branches = allOfValue as? [[String: Any]], branches.count == 1,
                  structuralKeywords.allSatisfy({ schema[$0] == nil })
            else { return nil }
            var merged = branches[0]
            if merged["$ref"] == nil {
                if merged["description"] == nil, let description = schema["description"] as? String { merged["description"] = description }
                if merged["title"] == nil, let title = schema["title"] as? String { merged["title"] = title }
            }
            guard let normalized = normalizeSchemaNode(merged, isRoot: false) else { return nil }
            return finalize(
                normalized,
                fallbackDescription: (schema["description"] as? String) ?? (merged["description"] as? String),
                fallbackTitle: (schema["title"] as? String) ?? (merged["title"] as? String),
            )
        }

        schema = sanitizedSchemaKeys(schema)

        for defsKey in ["$defs", "definitions"] where schema[defsKey] != nil {
            guard let defs = schema[defsKey] as? [String: Any] else { return nil }
            var normalizedDefs: [String: Any] = [:]
            for (name, defValue) in defs {
                guard let defSchema = defValue as? [String: Any],
                      let normalizedDef = normalizeSchemaNode(defSchema, isRoot: false)
                else { return nil }
                normalizedDefs[name] = normalizedDef
            }
            schema[defsKey] = normalizedDefs
        }

        if schema["$ref"] != nil {
            guard !isRoot,
                  let ref = schema["$ref"] as? String, !ref.isEmpty,
                  schema["$defs"] == nil, schema["definitions"] == nil,
                  structuralKeywords.subtracting(["$ref"]).allSatisfy({ schema[$0] == nil })
            else { return nil }
            return finalize(
                ["$ref": ref],
                fallbackDescription: schema["description"] as? String,
                fallbackTitle: schema["title"] as? String,
            )
        }

        if schema["anyOf"] != nil {
            guard !isRoot,
                  structuralKeywords.subtracting(["anyOf"]).allSatisfy({ schema[$0] == nil }),
                  let branches = schema["anyOf"] as? [[String: Any]], !branches.isEmpty
            else { return nil }
            var normalizedBranches: [[String: Any]] = []
            var sawNull = false
            for branch in branches {
                guard let normalizedBranch = normalizeSchemaNode(branch, isRoot: false) else { return nil }
                let expanded: [[String: Any]] = if normalizedBranch.count == 1, let nested = normalizedBranch["anyOf"] as? [[String: Any]] {
                    nested
                } else {
                    [normalizedBranch]
                }
                for item in expanded {
                    let isPureNull = item.count == 1 && item["type"] as? String == "null"
                    if isPureNull {
                        if sawNull { continue }
                        sawNull = true
                    }
                    normalizedBranches.append(item)
                }
            }
            schema["anyOf"] = normalizedBranches
            return finalize(schema)
        }

        guard let types = resolvedTypes(for: &schema, isRoot: isRoot) else { return nil }
        if isRoot { guard types == ["object"] else { return nil } }

        if !types.contains("object") {
            schema.removeValue(forKey: "required")
            schema.removeValue(forKey: "additionalProperties")
        }

        if schema["enum"] != nil {
            guard let enumValues = schema["enum"] as? [Any], !enumValues.isEmpty,
                  !types.contains("object"), !types.contains("array")
            else { return nil }
            let enumHasNull = enumValues.contains { $0 is NSNull }
            let typeHasNull = types.contains("null")
            if enumHasNull || typeHasNull {
                guard !isRoot else { return nil }
                guard let nullableEnum = nullableEnumSchema(from: schema, enumValues: enumValues, types: types) else { return nil }
                return finalize(nullableEnum)
            }
            guard enumValues.allSatisfy({ matchesSchemaTypes($0, types: types) }) else { return nil }
        }

        if types.contains("object") {
            switch schema["additionalProperties"] {
            case nil:
                schema["additionalProperties"] = false
            case let number as NSNumber where number.isBool:
                schema["additionalProperties"] = false
            case let dict as [String: Any] where dict.isEmpty:
                schema["additionalProperties"] = false
            default:
                return nil
            }
            if schema["properties"] == nil {
                schema["properties"] = [String: Any]()
                schema["required"] = [String]()
            } else {
                guard let rawProperties = schema["properties"] as? [String: Any] else { return nil }
                let originalRequired: Set<String>
                if let rawRequired = schema["required"] {
                    guard let array = rawRequired as? [Any] else { return nil }
                    let strings = array.compactMap { $0 as? String }
                    guard strings.count == array.count else { return nil }
                    originalRequired = Set(strings)
                } else {
                    originalRequired = []
                }
                var normalizedProperties: [String: Any] = [:]
                for (key, rawPropValue) in rawProperties {
                    guard let rawProp = rawPropValue as? [String: Any] else { return nil }
                    let rawDescription = rawProp["description"] as? String
                    let rawTitle = rawProp["title"] as? String
                    guard let normalizedProp = normalizeSchemaNode(rawProp, isRoot: false) else { return nil }
                    if originalRequired.contains(key) {
                        normalizedProperties[key] = normalizedProp
                    } else {
                        guard let nullableProp = makeNullable(normalizedProp, fallbackDescription: rawDescription, fallbackTitle: rawTitle) else {
                            return nil
                        }
                        normalizedProperties[key] = sanitizedSchemaKeys(nullableProp)
                    }
                }
                schema["properties"] = normalizedProperties
                schema["required"] = normalizedProperties.keys.sorted()
            }
        }

        if types.contains("array") {
            guard let rawItems = schema["items"] as? [String: Any],
                  let normalizedItems = normalizeSchemaNode(rawItems, isRoot: false)
            else { return nil }
            schema["items"] = normalizedItems
        }

        return finalize(schema)
    }

    private static func resolvedTypes(for schema: inout [String: Any], isRoot: Bool) -> [String]? {
        if let single = schema["type"] as? String {
            guard allowedSchemaTypes.contains(single) else { return nil }
            return [single]
        }
        if let array = schema["type"] as? [Any] {
            guard !array.isEmpty else { return nil }
            var unique: [String] = []
            for item in array {
                guard let name = item as? String, allowedSchemaTypes.contains(name) else { return nil }
                if !unique.contains(name) { unique.append(name) }
            }
            guard unique.filter({ $0 != "null" }).count <= 1 else { return nil }
            schema["type"] = unique.count == 1 ? unique[0] : unique
            return unique
        }
        guard schema["type"] == nil else { return nil }
        if isRoot || schema["properties"] != nil {
            schema["type"] = "object"
            return ["object"]
        }
        if schema["items"] != nil {
            schema["type"] = "array"
            return ["array"]
        }
        if let enumValues = schema["enum"] as? [Any], let inferred = inferredEnumTypes(from: enumValues) {
            schema["type"] = inferred.count == 1 ? inferred[0] : inferred
            return inferred
        }
        return nil
    }

    private static func inferredEnumTypes(from values: [Any]) -> [String]? {
        guard !values.isEmpty else { return nil }
        var types: [String] = []
        var sawNull = false
        for value in values {
            if value is NSNull {
                sawNull = true
                continue
            }
            let kind: String
            if value is String {
                kind = "string"
            } else if let number = value as? NSNumber {
                kind = number.isBool ? "boolean" : (number.isInteger ? "integer" : "number")
            } else {
                return nil
            }
            if !types.contains(kind) { types.append(kind) }
        }
        if types == ["integer", "number"] || types == ["number", "integer"] { types = ["number"] }
        guard types.count <= 1 else { return nil }
        if sawNull { types.append("null") }
        return types.isEmpty ? nil : types
    }

    private static func matchesSchemaTypes(_ value: Any, types: [String]) -> Bool {
        if value is NSNull { return types.contains("null") }
        if value is String { return types.contains("string") }
        if let number = value as? NSNumber {
            if number.isBool { return types.contains("boolean") }
            if number.isInteger { return types.contains("integer") || types.contains("number") }
            return types.contains("number")
        }
        return false
    }

    private static func nullableEnumSchema(from schema: [String: Any], enumValues: [Any], types: [String]) -> [String: Any]? {
        var inner = sanitizedSchemaKeys(schema)
        let description = inner.removeValue(forKey: "description") as? String
        let title = inner.removeValue(forKey: "title") as? String
        var wrapper: [String: Any] = [:]
        if let description { wrapper["description"] = description }
        if let title { wrapper["title"] = title }

        let nonNullValues = enumValues.filter { !($0 is NSNull) }
        if nonNullValues.isEmpty {
            guard types.contains("null") else { return nil }
            wrapper["type"] = "null"
            return sanitizedSchemaKeys(wrapper)
        }
        let nonNullTypes = types.filter { $0 != "null" }
        guard !nonNullTypes.isEmpty, nonNullValues.allSatisfy({ matchesSchemaTypes($0, types: nonNullTypes) }) else { return nil }
        inner["enum"] = nonNullValues
        inner["type"] = nonNullTypes.count == 1 ? nonNullTypes[0] : nonNullTypes
        wrapper["anyOf"] = [sanitizedSchemaKeys(inner), nullSchema]
        return sanitizedSchemaKeys(wrapper)
    }

    private static func makeNullable(_ schema: [String: Any], fallbackDescription: String?, fallbackTitle: String?) -> [String: Any]? {
        if let enumValues = schema["enum"] as? [Any] {
            let types: [String] = if let single = schema["type"] as? String {
                [single]
            } else if let array = schema["type"] as? [String] {
                array
            } else {
                []
            }
            var enriched = schema
            if enriched["description"] == nil, let fallbackDescription { enriched["description"] = fallbackDescription }
            if enriched["title"] == nil, let fallbackTitle { enriched["title"] = fallbackTitle }
            return nullableEnumSchema(from: enriched, enumValues: enumValues, types: types)
        }
        if schemaAllowsNull(schema) { return schema }
        if schema["$ref"] != nil {
            var wrapper: [String: Any] = ["anyOf": [schema, nullSchema]]
            if let fallbackDescription { wrapper["description"] = fallbackDescription }
            if let fallbackTitle { wrapper["title"] = fallbackTitle }
            return wrapper
        }
        var updated = schema
        if let anyOf = updated["anyOf"] as? [[String: Any]] {
            updated["anyOf"] = anyOf + [nullSchema]
            return updated
        }
        if let single = updated["type"] as? String {
            updated["type"] = [single, "null"]
            return updated
        }
        if let array = updated["type"] as? [String] {
            updated["type"] = array + ["null"]
            return updated
        }
        var inner = updated
        let description = (inner.removeValue(forKey: "description") as? String) ?? fallbackDescription
        let title = (inner.removeValue(forKey: "title") as? String) ?? fallbackTitle
        var wrapper: [String: Any] = ["anyOf": [inner, nullSchema]]
        if let description { wrapper["description"] = description }
        if let title { wrapper["title"] = title }
        return wrapper
    }

    private static func schemaAllowsNull(_ schema: [String: Any]) -> Bool {
        if let enumValues = schema["enum"] as? [Any] {
            guard enumValues.contains(where: { $0 is NSNull }) else { return false }
        }
        if schema["type"] as? String == "null" { return true }
        if let types = schema["type"] as? [String], types.contains("null") { return true }
        if let anyOf = schema["anyOf"] as? [[String: Any]], anyOf.contains(where: schemaAllowsNull) { return true }
        return false
    }

    // MARK: Input

    private static func input(from value: Any?, prompts: inout [String]) -> [[String: Any]] {
        if let text = value as? String { return [["type": "message", "role": "user", "content": text]] }
        var input: [[String: Any]] = []
        for var item in value as? [[String: Any]] ?? [] {
            switch item["type"] as? String ?? (item["role"] == nil ? "" : "message") {
            case "message":
                if item["role"] as? String == "system" {
                    guard !input.isEmpty else {
                        prompts.append(text(of: item["content"]))
                        continue
                    }
                    item["role"] = "developer"
                }
                guard let content = withoutAudio(item["content"]) else { continue }
                item["content"] = content
            case "function_call":
                item["namespace"] = namespace
            case "function_call_output":
                guard let output = withoutAudio(item["output"]) else { continue }
                item["output"] = output
            case "reasoning":
                // The provider kept no copy it could look up: only the sealed text it sent along gives it back its thoughts.
                guard (item["encrypted_content"] as? String)?.isEmpty == false else { continue }
                input.append(item)
                continue
            default:
                continue
            }
            // FlowDown makes these ids up; the provider knows no item by them.
            item.removeValue(forKey: "id")
            input.append(item)
        }
        return input
    }

    /// The content without audio, which the provider does not take, and nil when nothing else is left of it.
    private static func withoutAudio(_ content: Any?) -> Any? {
        guard let parts = content as? [[String: Any]] else { return content }
        let kept = parts.filter { $0["type"] as? String != "input_audio" }
        return kept.isEmpty && !parts.isEmpty ? nil : kept
    }

    private static func text(of content: Any?) -> String {
        if let text = content as? String { return text }
        return (content as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n\n")
    }

    // MARK: Tools

    /// The provider does not say how to name one function inside a namespace. With a single function "required" means the
    /// same; otherwise the choice stays as it is. Nothing in FlowDown asks for one function today.
    private static func toolChoice(_ choice: [String: Any], among functions: [[String: Any]]) -> Any? {
        guard choice["type"] as? String == "function" else { return nil }
        if functions.count == 1, functions[0]["name"] as? String == choice["name"] as? String { return "required" }
        return choice
    }
}
