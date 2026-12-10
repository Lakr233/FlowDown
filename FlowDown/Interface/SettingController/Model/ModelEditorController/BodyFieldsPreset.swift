import Foundation

enum BodyFieldsPreset {
    static let allReasoningKeys = ["reasoning", "reasoning_effort", "thinking", "enable_thinking", "thinking_mode", "thinking_budget"]

    enum ReasoningFormat: String, CaseIterable, Equatable, Sendable {
        case reasoning
        case reasoningEffort = "reasoning_effort"
        case thinking
        case enableThinking = "enable_thinking"
        case thinkingMode = "thinking_mode"

        var localizedSubtitle: String? {
            switch self {
            case .reasoning: String(localized: "OpenRouter / General")
            case .reasoningEffort: "OpenAI"
            case .thinking: "Anthropic"
            case .enableThinking: String(localized: "Qwen / Compatible")
            case .thinkingMode: nil
            }
        }
    }

    enum ReasoningEffort: String, CaseIterable, Equatable, Sendable {
        case minimal, low, medium, high, xhigh

        var localizedTitle: String {
            switch self {
            case .minimal: String(localized: "Minimal")
            case .low: String(localized: "Low")
            case .medium: String(localized: "Medium")
            case .high: String(localized: "High")
            case .xhigh: String(localized: "Extra High")
            }
        }
    }

    enum ReasoningBudget: Int, CaseIterable, Equatable, Sendable {
        case tokens512 = 512, tokens1024 = 1024, tokens4096 = 4096, tokens8192 = 8192
        var localizedTitle: String { String(localized: "\(rawValue) Tokens") }
    }

    enum SamplingParameter: String, CaseIterable, Equatable, Sendable {
        case temperature
        case topP = "top_p"
        case maxTokens = "max_tokens"
        case topK = "top_k"
        case minP = "min_p"
        case presencePenalty = "presence_penalty"
        case frequencyPenalty = "frequency_penalty"
        case repetitionPenalty = "repetition_penalty"
        case seed

        static let coreCases: [Self] = [.temperature, .topP, .maxTokens]
        static let advancedCases: [Self] = [.topK, .minP, .presencePenalty, .frequencyPenalty, .repetitionPenalty, .seed]

        var defaultValue: Any {
            switch self {
            case .temperature: 0.75
            case .topP: 0.9
            case .maxTokens: 4096
            case .topK: 40
            case .minP, .presencePenalty: 0.0
            case .frequencyPenalty: 0.5
            case .repetitionPenalty: 1.0
            case .seed: 42
            }
        }
    }

    enum ProviderOption: CaseIterable, Equatable, Sendable {
        case denyDataCollection, zeroDataRetention, providerOrder

        var localizedTitle: String {
            switch self {
            case .denyDataCollection: String(localized: "Deny Data Collection")
            case .zeroDataRetention: String(localized: "Zero Data Retention")
            case .providerOrder: String(localized: "Provider Order")
            }
        }

        fileprivate var spec: (key: String, defaultValue: Any, matches: (Any?) -> Bool) {
            switch self {
            case .denyDataCollection: ("data_collection", "deny", { ($0 as? String) == "deny" })
            case .zeroDataRetention: ("zdr", true, { BodyFieldsPreset.boolValue($0) == true })
            case .providerOrder: ("order", [String](), { $0 != nil })
            }
        }
    }

    enum ModalityDirection: CaseIterable, Equatable, Sendable {
        case input, output
        var jsonKey: String { self == .input ? "modalities" : "output_modalities" }
        var localizedTitle: String { self == .input ? String(localized: "Input") : String(localized: "Output") }
    }

    enum ModalityValue: String, CaseIterable, Equatable, Sendable {
        case text, image
        var localizedTitle: String { self == .text ? String(localized: "Text") : String(localized: "Image") }
    }

    static func hasAnyReasoningKey(in d: [String: Any]) -> Bool { allReasoningKeys.contains { d[$0] != nil } }
    static func activeReasoningFormat(in d: [String: Any]) -> ReasoningFormat? { ReasoningFormat.allCases.first { d[$0.rawValue] != nil } }
    static func activeReasoningBudgetPreset(in d: [String: Any]) -> ReasoningBudget? { activeReasoningBudget(in: d).flatMap(ReasoningBudget.init(rawValue:)) }
    static func clearReasoning(in d: inout [String: Any]) { allReasoningKeys.forEach { d[$0] = nil } }
    static func toggleDisableReasoning(in d: inout [String: Any]) { if isReasoningDisabled(in: d) { clearReasoning(in: &d) } else { disableReasoning(in: &d) } }
    static func setReasoningBudget(_ budget: ReasoningBudget, in d: inout [String: Any]) { setReasoningBudget(tokens: budget.rawValue, in: &d) }
    static func isSamplingParameterActive(_ p: SamplingParameter, in d: [String: Any]) -> Bool { d[p.rawValue] != nil }
    static func toggleSamplingParameter(_ p: SamplingParameter, in d: inout [String: Any]) { d[p.rawValue] = d[p.rawValue] != nil ? nil : p.defaultValue }
    static func isModalityActive(direction: ModalityDirection, modality: ModalityValue, in d: [String: Any]) -> Bool { (d[direction.jsonKey] as? [String])?.contains(modality.rawValue) ?? false }

    static func isReasoningDisabled(in d: [String: Any]) -> Bool {
        guard let format = activeReasoningFormat(in: d) else { return false }
        return switch format {
        case .reasoning: sub("reasoning", in: d).map { ($0["effort"] as? String) == "none" || boolValue($0["enabled"]) == false } ?? false
        case .reasoningEffort: (d["reasoning_effort"] as? String) == "none"
        case .thinking: (sub("thinking", in: d)?["type"] as? String) == "disabled"
        case .enableThinking: boolValue(d["enable_thinking"]) == false
        case .thinkingMode: (sub("thinking_mode", in: d)?["type"] as? String) == "disabled"
        }
    }

    static func activeReasoningEffort(in d: [String: Any]) -> ReasoningEffort? {
        guard !isReasoningDisabled(in: d) else { return nil }
        return ((sub("reasoning", in: d)?["effort"] as? String) ?? (d["reasoning_effort"] as? String)).flatMap(ReasoningEffort.init(rawValue:))
    }

    static func activeReasoningBudget(in d: [String: Any]) -> Int? {
        guard !isReasoningDisabled(in: d) else { return nil }
        return intValue(sub("reasoning", in: d)?["max_tokens"]) ?? intValue(sub("thinking", in: d)?["budget_tokens"]) ?? intValue(d["thinking_budget"])
    }

    static func disableReasoning(in d: inout [String: Any]) {
        let format = activeReasoningFormat(in: d) ?? .reasoning
        let preserved = sub(format.rawValue, in: d) ?? [:]
        clearReasoning(in: &d)
        writeDisabled(format, into: &d, preserving: preserved)
    }

    static func setReasoningEffort(_ effort: ReasoningEffort, in d: inout [String: Any]) {
        let current = activeReasoningFormat(in: d)
        var preserved = current == .reasoning ? (sub("reasoning", in: d) ?? [:]) : [:]
        clearReasoning(in: &d)
        if current == .reasoningEffort {
            d["reasoning_effort"] = effort.rawValue
        } else {
            preserved["max_tokens"] = nil
            preserved["enabled"] = nil
            preserved["effort"] = effort.rawValue
            d["reasoning"] = preserved
        }
    }

    static func setReasoningBudget(tokens: Int, in d: inout [String: Any]) {
        let current = activeReasoningFormat(in: d)
        var preserved = current.flatMap { sub($0.rawValue, in: d) } ?? [:]
        clearReasoning(in: &d)
        switch current {
        case .thinking:
            preserved["type"] = "enabled"
            preserved["budget_tokens"] = tokens
            d["thinking"] = preserved
        case .enableThinking:
            d["enable_thinking"] = true
            d["thinking_budget"] = tokens
        case .thinkingMode:
            preserved["type"] = "enabled"
            d["thinking_mode"] = preserved
            d["thinking_budget"] = tokens
        case .reasoning, .reasoningEffort, .none:
            preserved["effort"] = nil
            preserved["enabled"] = nil
            preserved["max_tokens"] = tokens
            d["reasoning"] = preserved
        }
    }

    static func setReasoningFormat(_ target: ReasoningFormat, in d: inout [String: Any]) {
        let wasDisabled = isReasoningDisabled(in: d)
        let effort = activeReasoningEffort(in: d)
        let budget = activeReasoningBudget(in: d)
        clearReasoning(in: &d)
        guard !wasDisabled else {
            writeDisabled(target, into: &d)
            return
        }
        switch target {
        case .reasoning:
            if let effort { d["reasoning"] = ["effort": effort.rawValue] }
            else if let budget { d["reasoning"] = ["max_tokens": budget] }
            else { d["reasoning"] = ["enabled": true] }
        case .reasoningEffort: d["reasoning_effort"] = (effort ?? .medium).rawValue
        case .thinking: d["thinking"] = budget.map { ["type": "enabled", "budget_tokens": $0] as [String: Any] } ?? ["type": "enabled"]
        case .enableThinking:
            d["enable_thinking"] = true
            if let budget { d["thinking_budget"] = budget }
        case .thinkingMode:
            d["thinking_mode"] = ["type": "enabled"]
            if let budget { d["thinking_budget"] = budget }
        }
    }

    static func isProviderOptionActive(_ option: ProviderOption, in d: [String: Any]) -> Bool {
        let spec = option.spec
        return sub("provider", in: d).map { spec.matches($0[spec.key]) } ?? false
    }

    static func toggleProviderOption(_ option: ProviderOption, in d: inout [String: Any]) {
        let spec = option.spec
        var provider = sub("provider", in: d) ?? [:]
        provider[spec.key] = spec.matches(provider[spec.key]) ? nil : spec.defaultValue
        d["provider"] = provider.isEmpty ? nil : provider
    }

    static func toggleModality(direction: ModalityDirection, modality: ModalityValue, in d: inout [String: Any]) {
        var values = d[direction.jsonKey] as? [String] ?? []
        if values.contains(modality.rawValue) { values.removeAll { $0 == modality.rawValue } }
        else { values = Array(Set(values + [modality.rawValue])).sorted() }
        d[direction.jsonKey] = values.isEmpty ? nil : values
    }

    private static func writeDisabled(_ format: ReasoningFormat, into d: inout [String: Any], preserving sub: [String: Any] = [:]) {
        var sub = sub
        switch format {
        case .reasoning:
            sub["max_tokens"] = nil
            sub["enabled"] = nil
            sub["effort"] = "none"
            d["reasoning"] = sub
        case .reasoningEffort: d["reasoning_effort"] = "none"
        case .thinking:
            sub["budget_tokens"] = nil
            sub["type"] = "disabled"
            d["thinking"] = sub
        case .enableThinking: d["enable_thinking"] = false
        case .thinkingMode:
            sub["type"] = "disabled"
            d["thinking_mode"] = sub
        }
    }

    private static func sub(_ key: String, in d: [String: Any]) -> [String: Any]? { d[key] as? [String: Any] }

    private static func boolValue(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    private static func intValue(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let d = number.doubleValue
        return (d.isFinite && floor(d) == d) ? number.intValue : nil
    }
}
