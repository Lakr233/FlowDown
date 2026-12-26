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

        let functions = (root["tools"] as? [[String: Any]] ?? []).filter { $0["type"] as? String == "function" }
        guard !functions.isEmpty else {
            for field in ["tools", "tool_choice", "parallel_tool_calls"] { body.removeValue(forKey: field) }
            return body
        }
        body["tools"] = [["type": "namespace", "name": namespace, "description": namespaceDescription, "tools": functions] as [String: Any]]
        if let choice = root["tool_choice"] as? [String: Any] { body["tool_choice"] = toolChoice(choice, among: functions) }
        return body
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
