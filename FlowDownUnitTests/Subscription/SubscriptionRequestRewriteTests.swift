@testable import ChatClientKit
@testable import FlowDown
import Foundation
import KWWKAI
import MCP
import Storage
import Testing

/// `SubscriptionRequestRewrite`: what is left of a request body, and what it looks like.
struct SubscriptionRequestRewriteTests {
    typealias Object = [String: Any]

    private static func function(_ name: String, strict: Bool = false) -> Object {
        ["type": "function", "name": name, "description": "Does \(name).", "parameters": ["type": "object"], "strict": strict]
    }

    private static func strictEmptyFunction(_ name: String) -> Object {
        [
            "type": "function", "name": name, "description": "Does \(name).",
            "parameters": ["type": "object", "properties": Object(), "required": [String](), "additionalProperties": false] as Object,
            "strict": true,
        ]
    }

    private static func message(_ role: String, _ parts: [Object], id: String? = nil) -> Object {
        var item: Object = ["type": "message", "role": role, "content": parts]
        item["id"] = id
        return item
    }

    private static func text(_ text: String) -> Object { ["type": "input_text", "text": text] }

    private static func rewritten(_ root: Object) throws -> Object {
        let data = try #require(SubscriptionRequestRewrite.body(from: JSONSerialization.data(withJSONObject: root)))
        return try #require(JSONSerialization.jsonObject(with: data) as? Object)
    }

    private static func input(_ body: Object) -> [Object] { body["input"] as? [Object] ?? [] }

    private static func same(_ lhs: Any?, _ rhs: Any) -> Bool { (lhs as? NSObject)?.isEqual(rhs) == true }

    @Test
    func `only the fields the provider takes go out, and it is told to keep nothing and to stream`() throws {
        var root: Object = [
            "model": "gpt-6.1-sol", "input": [Self.message("user", [Self.text("Hi")])], "reasoning": ["effort": "high"], "text": ["verbosity": "low"],
            "include": ["reasoning.encrypted_content"], "prompt_cache_key": "key", "store": true, "stream": false,
        ]
        for field in [
            "background", "conversation", "max_output_tokens", "max_tool_calls", "metadata", "moderation", "multi_agent", "prompt", "prompt_cache_retention",
            "safety_identifier", "temperature", "top_logprobs", "top_p", "truncation", "user", "previous_response_id", "service_tier", "something_new",
        ] { root[field] = "x" }
        let body = try Self.rewritten(root)
        #expect(Set(body.keys) == ["model", "input", "reasoning", "text", "include", "prompt_cache_key", "store", "stream"])
        #expect(body["store"] as? Bool == false && body["stream"] as? Bool == true)
        #expect(Self.same(body["reasoning"], ["effort": "high"]) && body["prompt_cache_key"] as? String == "key")
        #expect(SubscriptionRequestRewrite.body(from: Data("[]".utf8)) == nil)
    }

    @Test
    func `the system prompt becomes instructions, and a system message in the middle one of the developer`() throws {
        let body = try Self.rewritten([
            "model": "m", "instructions": " First. ",
            "input": [
                Self.message("system", [Self.text("Second.")]), ["role": "system", "content": "Third."], Self.message("developer", [Self.text("Fourth.")]),
                Self.message("user", [Self.text("Hi")]), Self.message("system", [Self.text("Later.")]),
            ],
        ])
        #expect(body["instructions"] as? String == "First.\n\nSecond.\n\nThird.")
        #expect(Self.input(body).map { $0["role"] as? String } == ["developer", "user", "developer"])
        #expect(Self.same(Self.input(body).last?["content"], [Self.text("Later.")]))
        #expect(try Self.rewritten(["input": [Self.message("system", [Self.text(" ")]), Self.message("user", [Self.text("Hi")])]])["instructions"] == nil)
        #expect(Self.same(try Self.rewritten(["input": "Hi"])["input"], [["type": "message", "role": "user", "content": "Hi"]]))
    }

    @Test
    func `calls name their namespace, ids FlowDown made up are left out, and sealed reasoning stays whole`() throws {
        let sealed: Object = ["type": "reasoning", "id": "rs_1", "summary": [Any](), "encrypted_content": "sealed"]
        let input = Self.input(try Self.rewritten(["input": [
            Self.message("user", [Self.text("Hi")], id: "msg_1"), sealed,
            ["type": "function_call", "id": "fc_1", "call_id": "call_1", "name": "lookup", "arguments": "{}"] as Object,
            ["type": "function_call_output", "id": "fco_1", "call_id": "call_1", "output": "Found."] as Object,
            ["type": "reasoning", "id": "rs_2", "summary": [Any]()] as Object, ["type": "item_reference", "id": "msg_9"] as Object,
            ["type": "image_generation_call", "id": "ig_1", "result": "x"] as Object,
        ]]))
        #expect(input.map { $0["type"] as? String } == ["message", "reasoning", "function_call", "function_call_output"])
        #expect(input[0]["id"] == nil && Self.same(input[1], sealed))
        #expect(Self.same(input[2], ["type": "function_call", "call_id": "call_1", "name": "lookup", "arguments": "{}", "namespace": "flowdown"]))
        #expect(Self.same(input[3], ["type": "function_call_output", "call_id": "call_1", "output": "Found."]))
    }

    @Test
    func `audio does not go out`() throws {
        let audio: Object = ["type": "input_audio", "input_audio": ["data": "AAAA", "format": "wav"]]
        let image: Object = ["type": "input_image", "image_url": "data:image/png;base64,AAAA", "detail": "auto"]
        let input = Self.input(try Self.rewritten(["input": [
            Self.message("user", [audio, Self.text("Listen."), image]), Self.message("user", [audio]),
            ["type": "function_call_output", "call_id": "call_1", "output": [audio, Self.text("Found.")]] as Object,
        ]]))
        #expect(input.count == 2)
        #expect(Self.same(input[0]["content"], [Self.text("Listen."), image]) && Self.same(input[1]["output"], [Self.text("Found.")]))
    }

    @Test
    func `functions go out in one namespace normalized for strict mode, the provider's own tools never`() throws {
        let input = [Self.message("user", [Self.text("Hi")])]
        let functions = [Self.function("lookup"), Self.function("mcp_search", strict: true)]
        let expected = [Self.strictEmptyFunction("lookup"), Self.strictEmptyFunction("mcp_search")]
        let hosted: [Object] = ["image_generation", "file_search", "code_interpreter", "tool_search", "mcp", "computer_use_preview", "web_search"].map { ["type": $0] }
        let body = try Self.rewritten(["input": input, "tools": hosted + functions, "tool_choice": "auto", "parallel_tool_calls": true])
        let tools = try #require(body["tools"] as? [Object])
        #expect(tools.count == 1 && Set(tools[0].keys) == ["type", "name", "description", "tools"])
        #expect(tools[0]["type"] as? String == "namespace" && tools[0]["name"] as? String == "flowdown" && Self.same(tools[0]["tools"], expected))
        #expect(body["tool_choice"] as? String == "auto" && body["parallel_tool_calls"] as? Bool == true)

        let none = try Self.rewritten(["input": input, "tools": hosted, "tool_choice": "required", "parallel_tool_calls": true])
        #expect(Set(none.keys) == ["input", "store", "stream"])
    }

    @Test
    func `a choice of one function is kept when it is the only one`() throws {
        let choice: Object = ["type": "function", "name": "lookup"]
        func sent(_ choice: Object, _ functions: [Object]) throws -> Any? { try Self.rewritten(["input": "Hi", "tools": functions, "tool_choice": choice])["tool_choice"] }
        #expect(try sent(choice, [Self.function("lookup")]) as? String == "required")
        #expect(Self.same(try sent(choice, [Self.function("lookup"), Self.function("other")]), choice))
        #expect(try sent(["type": "image_generation"], [Self.function("lookup")]) == nil)
    }

    // MARK: Strict JSON Schema Normalization

    /// Local validator mirroring OpenAI's strict JSON Schema rules so tests fail immediately on any schema OpenAI would reject.
    private static func validateOpenAIStrictSchema(_ schema: Object, path: String, isRoot: Bool = true) -> [String] {
        let forbiddenKeywords: Set<String> = [
            "minimum", "maximum", "exclusiveMinimum", "exclusiveMaximum", "multipleOf",
            "minLength", "maxLength", "pattern", "format", "default", "const",
            "minItems", "maxItems", "uniqueItems", "minProperties", "maxProperties",
            "propertyNames", "patternProperties", "unevaluatedProperties", "unevaluatedItems",
            "contains", "minContains", "maxContains", "examples", "$schema", "$id",
            "readOnly", "writeOnly", "deprecated", "not", "oneOf", "allOf", "if", "then", "else",
            "dependentSchemas", "dependentRequired", "dependencies", "prefixItems",
        ]
        let allowedTypes: Set<String> = ["string", "number", "integer", "boolean", "object", "array", "null"]
        var errors: [String] = []

        for key in schema.keys where forbiddenKeywords.contains(key) {
            errors.append("\(path): forbidden strict keyword '\(key)'")
        }

        for defsKey in ["$defs", "definitions"] {
            if let defs = schema[defsKey] as? Object {
                for (name, defValue) in defs {
                    if let defSchema = defValue as? Object {
                        errors += validateOpenAIStrictSchema(defSchema, path: "\(path).\(defsKey).\(name)", isRoot: false)
                    } else {
                        errors.append("\(path).\(defsKey).\(name): definition must be a schema object")
                    }
                }
            }
        }

        if let ref = schema["$ref"] as? String {
            if isRoot { errors.append("\(path): root cannot be $ref") }
            if ref.isEmpty { errors.append("\(path): empty $ref") }
            if Set(schema.keys) != ["$ref"] { errors.append("\(path): $ref cannot have sibling keys \(schema.keys.sorted())") }
            return errors
        }

        if let anyOf = schema["anyOf"] as? [Object] {
            if isRoot { errors.append("\(path): root cannot be anyOf") }
            if anyOf.isEmpty { errors.append("\(path): empty anyOf") }
            for forbidden in ["type", "enum", "properties", "required", "additionalProperties", "items", "$ref"] where schema[forbidden] != nil {
                errors.append("\(path): anyOf cannot have sibling keyword '\(forbidden)'")
            }
            for (index, branch) in anyOf.enumerated() {
                errors += validateOpenAIStrictSchema(branch, path: "\(path).anyOf[\(index)]", isRoot: false)
            }
            return errors
        }

        let types: [String]
        if let single = schema["type"] as? String {
            types = [single]
        } else if let array = schema["type"] as? [String], !array.isEmpty {
            types = array
        } else {
            errors.append("\(path): missing valid 'type'")
            return errors
        }
        for typeName in types where !allowedTypes.contains(typeName) {
            errors.append("\(path): unsupported type '\(typeName)'")
        }
        if isRoot, types != ["object"] {
            errors.append("\(path): root type must be 'object', got \(types)")
        }

        if let enumValues = schema["enum"] as? [Any] {
            if enumValues.isEmpty { errors.append("\(path): empty enum") }
            if types.contains("null") { errors.append("\(path): enum schema must use anyOf rather than type containing 'null'") }
            if enumValues.contains(where: { $0 is NSNull }) { errors.append("\(path): enum must not mix null directly") }
            for value in enumValues {
                let ok: Bool = if value is String {
                    types.contains("string")
                } else if let num = value as? NSNumber {
                    num.isBool ? types.contains("boolean") : (num.isInteger ? (types.contains("integer") || types.contains("number")) : types.contains("number"))
                } else {
                    false
                }
                if !ok { errors.append("\(path): enum value \(value) does not match types \(types)") }
            }
        }

        if types.contains("object") {
            let additional = schema["additionalProperties"] as? NSNumber
            if additional == nil || !additional!.isBool || additional!.boolValue != false {
                errors.append("\(path): additionalProperties must be false")
            }
            guard let properties = schema["properties"] as? Object else {
                errors.append("\(path): object must have 'properties'")
                return errors
            }
            guard let required = schema["required"] as? [String] else {
                errors.append("\(path): object must have 'required' string array")
                return errors
            }
            let expectedRequired = properties.keys.sorted()
            if required != expectedRequired {
                errors.append("\(path): required \(required) must match sorted properties \(expectedRequired)")
            }
            for key in expectedRequired {
                if let prop = properties[key] as? Object {
                    errors += validateOpenAIStrictSchema(prop, path: "\(path).properties.\(key)", isRoot: false)
                } else {
                    errors.append("\(path).properties.\(key): property must be a schema object")
                }
            }
        } else {
            if schema["required"] != nil { errors.append("\(path): non-object schema must not have 'required'") }
            if schema["additionalProperties"] != nil { errors.append("\(path): non-object schema must not have 'additionalProperties'") }
        }

        if types.contains("array") {
            if let items = schema["items"] as? Object {
                errors += validateOpenAIStrictSchema(items, path: "\(path).items", isRoot: false)
            } else {
                errors.append("\(path): array must define object 'items'")
            }
        }

        return errors
    }

    private static func allowsNull(_ schema: Object) -> Bool {
        if schema["type"] as? String == "null" { return true }
        if let types = schema["type"] as? [String], types.contains("null") { return true }
        if let branches = schema["anyOf"] as? [Object] { return branches.contains(where: allowsNull) }
        return false
    }

    /// Full pipeline test with all real built-in tools + a rich MCP tool:
    /// `ModelToolSet` -> `KWWKModelFactory` -> `KWWKRequestRewrite` -> `SubscriptionRequestRewrite`.
    @Test
    func `real built-in tools and MCP tool through KWWK and ChatGPT rewrite pass strict OpenAI validation`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        let mcpSchema: Value = .object([
            "type": .string("object"),
            "properties": .object([
                "query": .object([
                    "type": .string("string"),
                    "minLength": .int(1),
                    "maxLength": .int(200),
                    "pattern": .string("^[a-zA-Z0-9 ]+$"),
                    "description": .string("Search query"),
                ]),
                "sort": .object([
                    "type": .string("string"),
                    "enum": .array([.string("relevance"), .string("recent")]),
                    "default": .string("relevance"),
                    "description": .string("Sort order"),
                ]),
                "limit": .object([
                    "type": .string("integer"),
                    "minimum": .int(1),
                    "maximum": .int(100),
                ]),
                "filter": .object([
                    "type": .string("object"),
                    "properties": .object([
                        "tag": .object(["type": .string("string"), "format": .string("slug")]),
                        "tags": .object([
                            "type": .string("array"),
                            "items": .object(["type": .string("string"), "minLength": .int(1)]),
                            "uniqueItems": .bool(true),
                        ]),
                    ]),
                    "required": .array([.string("tag")]),
                ]),
                "extra_ref": .object([
                    "$ref": .string("#/$defs/Meta"),
                    "description": .string("Optional metadata"),
                ]),
            ]),
            "required": .array([.string("query")]),
            "$defs": .object([
                "Meta": .object([
                    "type": .string("object"),
                    "properties": .object(["source": .object(["type": .string("string")])]),
                    "required": .array([.string("source")]),
                ]),
            ]),
        ])
        let mcpTool = MCPTool(
            toolInfo: MCPToolInfo(name: "mcp_rich_search", description: "Rich MCP search.", inputSchema: mcpSchema, serverID: "rewrite-test-server", serverName: "mcp.example.com"),
            mcpService: .shared,
        )
        let builtIn = ModelToolsManager.shared.tools
        #if targetEnvironment(macCatalyst)
            #expect(builtIn.count == 10)
        #else
            #expect(builtIn.count == 11)
        #endif
        let toolSet = ModelToolSet(tools: builtIn.map { $0 as any ModelTool } + [mcpTool])
        let definitions = try #require(toolSet.definitions)
        let kwwkTools = KWWKToolConversion.tools(from: definitions)
        let context = KWWKAI.Context(
            systemPrompt: "You are FlowDown.",
            messages: [.user(KWWKAI.UserMessage(text: "Hello"))],
            tools: kwwkTools,
        )

        // 1. Non-ChatGPT paths (both Chat Completions and Responses API):
        //    only the MCP tool is `strict: true`; every built-in tool remains `strict: false`.
        let expectedNonChatGPTStrict = Array(repeating: Optional(false), count: builtIn.count) + [Optional(true)]
        for format in [CloudModel.ResponseFormat.chatCompletions, .responses] {
            let endpoint = format == .responses ? "https://api.openai.com/v1/responses" : "https://api.openai.com/v1/chat/completions"
            let config = KWWKModelFactory.Configuration(
                identifier: "gpt-4.1", endpoint: endpoint, token: "sk-test", capabilities: [.tool], responseFormat: format,
            )
            let captured = try await KWWKSend.capture(config, context: context, tools: definitions)
            #expect(KWWKBridgeTests.strictFlags(captured.body) == expectedNonChatGPTStrict, "format \(format)")
        }

        // 2. ChatGPT path (`KWWKModelFactory` Responses body -> `SubscriptionRequestRewrite`):
        let responsesConfig = KWWKModelFactory.Configuration(
            identifier: "gpt-6.3-astra", endpoint: "https://api.openai.com/v1/responses", token: "sk-test", capabilities: [.tool], responseFormat: .responses,
        )
        let kwwkResponses = try await KWWKSend.capture(responsesConfig, context: context, tools: definitions)
        let rewrittenData = try #require(SubscriptionRequestRewrite.body(from: kwwkResponses.body))
        let rewrittenRoot = try #require(JSONSerialization.jsonObject(with: rewrittenData) as? Object)
        let outerTools = try #require(rewrittenRoot["tools"] as? [Object])
        #expect(outerTools.count == 1 && outerTools[0]["type"] as? String == "namespace" && outerTools[0]["name"] as? String == "flowdown")
        let namespaceTools = try #require(outerTools[0]["tools"] as? [Object])
        #expect(namespaceTools.count == builtIn.count + 1)

        var byName: [String: Object] = [:]
        for fn in namespaceTools {
            let name = try #require(fn["name"] as? String)
            byName[name] = fn
            #expect(fn["strict"] as? Bool == true, "\(name) must be strict: true in ChatGPT namespace")
            let params = try #require(fn["parameters"] as? Object, "\(name) missing parameters")
            let errors = Self.validateOpenAIStrictSchema(params, path: name, isRoot: true)
            #expect(errors.isEmpty, "\(name) failed OpenAI strict validation: \(errors.joined(separator: ", "))")
        }

        // Spot-check query_calendar_events (the exact tool from live report 6990).
        let queryCalParams = try #require(byName["query_calendar_events"]?["parameters"] as? Object)
        let queryCalProps = try #require(queryCalParams["properties"] as? Object)
        #expect(queryCalParams["required"] as? [String] == ["calendar_name", "end_date", "include_all_day", "query", "reason", "start_date"])
        #expect((queryCalProps["reason"] as? Object)?["type"] as? String == "string")
        #expect((queryCalProps["start_date"] as? Object)?["type"] as? [String] == ["string", "null"])
        #expect((queryCalProps["include_all_day"] as? Object)?["type"] as? [String] == ["boolean", "null"])

        // Spot-check all 5 built-in tools with optional enums: wrapped in anyOf + null with description preserved.
        let optionalEnumChecks: [(tool: String, param: String, values: [String])] = [
            ("query_reminders", "status", ["incomplete", "completed", "all"]),
            ("add_reminder", "priority", ["none", "low", "medium", "high"]),
            ("update_reminder", "priority", ["none", "low", "medium", "high"]),
            ("update_calendar_event", "span", ["this", "future"]),
            ("delete_calendar_event", "span", ["this", "future"]),
        ]
        for check in optionalEnumChecks {
            let props = try #require((byName[check.tool]?["parameters"] as? Object)?["properties"] as? Object)
            let field = try #require(props[check.param] as? Object)
            #expect(field["type"] == nil && field["enum"] == nil && (field["description"] as? String)?.isEmpty == false, "\(check.tool).\(check.param)")
            let branches = try #require(field["anyOf"] as? [Object])
            #expect(branches.count == 2 && Self.allowsNull(field), "\(check.tool).\(check.param)")
            #expect(branches[0]["type"] as? String == "string" && branches[0]["enum"] as? [String] == check.values, "\(check.tool).\(check.param)")
            #expect(branches[1]["type"] as? String == "null", "\(check.tool).\(check.param)")
        }

        // Spot-check MCP tool: unsupported keywords stripped, optional enum & $ref wrapped cleanly.
        let mcpParams = try #require(byName["mcp_rich_search"]?["parameters"] as? Object)
        let mcpProps = try #require(mcpParams["properties"] as? Object)
        let mcpQuery = try #require(mcpProps["query"] as? Object)
        #expect(mcpQuery["type"] as? String == "string" && mcpQuery["minLength"] == nil && mcpQuery["maxLength"] == nil && mcpQuery["pattern"] == nil)
        let mcpSort = try #require(mcpProps["sort"] as? Object)
        #expect(mcpSort["default"] == nil && mcpSort["anyOf"] != nil && mcpSort["description"] as? String == "Sort order")
        let mcpLimit = try #require(mcpProps["limit"] as? Object)
        #expect(mcpLimit["type"] as? [String] == ["integer", "null"] && mcpLimit["minimum"] == nil && mcpLimit["maximum"] == nil)
        let mcpRef = try #require(mcpProps["extra_ref"] as? Object)
        #expect(mcpRef["description"] as? String == "Optional metadata" && (mcpRef["anyOf"] as? [Object])?.count == 2)
    }

    @Test
    func `non-strictifiable third-party MCP schemas fall back to strict false while valid siblings stay strict true`() throws {
        let mapTool: Object = [
            "type": "function", "name": "mcp_dynamic_map", "description": "Dynamic map.", "strict": true,
            "parameters": [
                "type": "object",
                "properties": ["headers": ["type": "object", "additionalProperties": ["type": "string"]]],
                "required": ["headers"],
            ] as Object,
        ]
        let nonObjectRoot: Object = [
            "type": "function", "name": "mcp_string_root", "description": "Non-object root.", "strict": true,
            "parameters": ["type": "string"],
        ]
        let notKeywordTool: Object = [
            "type": "function", "name": "mcp_not_schema", "description": "Uses not.", "strict": true,
            "parameters": ["type": "object", "properties": ["x": ["not": ["type": "null"]]], "required": ["x"]],
        ]
        let oneOfTool: Object = [
            "type": "function", "name": "mcp_oneof", "description": "Uses oneOf.", "strict": true,
            "parameters": ["type": "object", "properties": ["v": ["oneOf": [["type": "string"], ["type": "integer"]]]], "required": ["v"]],
        ]
        let untypedPropTool: Object = [
            "type": "function", "name": "mcp_untyped", "description": "Untyped JSON.", "strict": true,
            "parameters": ["type": "object", "properties": ["payload": Object()], "required": ["payload"]],
        ]
        let arrayWithoutItemsTool: Object = [
            "type": "function", "name": "mcp_bare_array", "description": "Array without items.", "strict": true,
            "parameters": ["type": "object", "properties": ["list": ["type": "array"]], "required": ["list"]],
        ]
        let validTool: Object = [
            "type": "function", "name": "query_calendar_events", "description": "Valid.", "strict": false,
            "parameters": [
                "type": "object",
                "properties": ["query": ["type": "string"], "reason": ["type": "string"]],
                "required": ["reason"],
                "additionalProperties": false,
            ] as Object,
        ]

        let body = try Self.rewritten([
            "input": [Self.message("user", [Self.text("Hi")])],
            "tools": [mapTool, nonObjectRoot, notKeywordTool, oneOfTool, untypedPropTool, arrayWithoutItemsTool, validTool],
        ])
        let namespaceTools = try #require((body["tools"] as? [Object])?.first?["tools"] as? [Object])
        let byName = Dictionary(uniqueKeysWithValues: namespaceTools.compactMap { fn in (fn["name"] as? String).map { ($0, fn) } })

        for unstrictifiable in ["mcp_dynamic_map", "mcp_string_root", "mcp_not_schema", "mcp_oneof", "mcp_untyped", "mcp_bare_array"] {
            let fn = try #require(byName[unstrictifiable], "missing \(unstrictifiable)")
            #expect(fn["strict"] as? Bool == false, "\(unstrictifiable) must fall back to strict: false")
        }
        let valid = try #require(byName["query_calendar_events"])
        #expect(valid["strict"] as? Bool == true)
        let validParams = try #require(valid["parameters"] as? Object)
        #expect(Self.validateOpenAIStrictSchema(validParams, path: "query_calendar_events", isRoot: true).isEmpty)
    }
}
