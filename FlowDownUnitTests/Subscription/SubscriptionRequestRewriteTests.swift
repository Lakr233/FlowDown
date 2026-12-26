@testable import FlowDown
import Foundation
import Testing

/// `SubscriptionRequestRewrite`: what is left of a request body, and what it looks like.
struct SubscriptionRequestRewriteTests {
    typealias Object = [String: Any]

    private static func function(_ name: String, strict: Bool = false) -> Object {
        ["type": "function", "name": name, "description": "Does \(name).", "parameters": ["type": "object"], "strict": strict]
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
    func `functions go out in one namespace as they are, the provider's own tools never`() throws {
        let input = [Self.message("user", [Self.text("Hi")])]
        let functions = [Self.function("lookup"), Self.function("mcp_search", strict: true)]
        let hosted: [Object] = ["image_generation", "file_search", "code_interpreter", "tool_search", "mcp", "computer_use_preview", "web_search"].map { ["type": $0] }
        let body = try Self.rewritten(["input": input, "tools": hosted + functions, "tool_choice": "auto", "parallel_tool_calls": true])
        let tools = try #require(body["tools"] as? [Object])
        #expect(tools.count == 1 && Set(tools[0].keys) == ["type", "name", "description", "tools"])
        #expect(tools[0]["type"] as? String == "namespace" && tools[0]["name"] as? String == "flowdown" && Self.same(tools[0]["tools"], functions))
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
}
