import Foundation

enum BodyFieldsPreset {
    static let allReasoningKeys: [String] = [
        "reasoning",
        "reasoning_effort",
        "thinking",
        "enable_thinking",
        "thinking_mode",
        "thinking_budget",
    ]

    enum ReasoningFormat: String, CaseIterable, Equatable, Sendable {
        case reasoning
        case reasoningEffort = "reasoning_effort"
        case thinking
        case enableThinking = "enable_thinking"
        case thinkingMode = "thinking_mode"

        var localizedSubtitle: String? {
            switch self {
            case .reasoning:
                String(localized: "OpenRouter / General")
            case .reasoningEffort:
                "OpenAI"
            case .thinking:
                "Anthropic"
            case .enableThinking:
                String(localized: "Qwen / Compatible")
            case .thinkingMode:
                nil
            }
        }
    }

    enum ReasoningEffort: String, CaseIterable, Equatable, Sendable {
        case minimal
        case low
        case medium
        case high
        case xhigh

        var localizedTitle: String {
            switch self {
            case .minimal:
                String(localized: "Minimal")
            case .low:
                String(localized: "Low")
            case .medium:
                String(localized: "Medium")
            case .high:
                String(localized: "High")
            case .xhigh:
                String(localized: "Extra High")
            }
        }
    }

    enum ReasoningBudget: Int, CaseIterable, Equatable, Sendable {
        case tokens512 = 512
        case tokens1024 = 1024
        case tokens4096 = 4096
        case tokens8192 = 8192

        var localizedTitle: String {
            String(localized: "\(rawValue) Tokens")
        }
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

        static let coreCases: [Self] = [
            .temperature,
            .topP,
            .maxTokens,
        ]

        static let advancedCases: [Self] = [
            .topK,
            .minP,
            .presencePenalty,
            .frequencyPenalty,
            .repetitionPenalty,
            .seed,
        ]

        var defaultValue: Any {
            switch self {
            case .temperature: 0.75
            case .topP: 0.9
            case .maxTokens: 4096
            case .topK: 40
            case .minP: 0.0
            case .presencePenalty: 0.0
            case .frequencyPenalty: 0.5
            case .repetitionPenalty: 1.0
            case .seed: 42
            }
        }
    }

    enum ProviderOption: CaseIterable, Equatable, Sendable {
        case denyDataCollection
        case zeroDataRetention
        case providerOrder

        var localizedTitle: String {
            switch self {
            case .denyDataCollection:
                String(localized: "Deny Data Collection")
            case .zeroDataRetention:
                String(localized: "Zero Data Retention")
            case .providerOrder:
                String(localized: "Provider Order")
            }
        }
    }

    enum ModalityDirection: CaseIterable, Equatable, Sendable {
        case input
        case output

        var jsonKey: String {
            switch self {
            case .input: "modalities"
            case .output: "output_modalities"
            }
        }

        var localizedTitle: String {
            switch self {
            case .input: String(localized: "Input")
            case .output: String(localized: "Output")
            }
        }
    }

    enum ModalityValue: String, CaseIterable, Equatable, Sendable {
        case text
        case image

        var localizedTitle: String {
            switch self {
            case .text: String(localized: "Text")
            case .image: String(localized: "Image")
            }
        }
    }
}

// MARK: - Reasoning State & Mutations

extension BodyFieldsPreset {
    static func hasAnyReasoningKey(in dictionary: [String: Any]) -> Bool {
        allReasoningKeys.contains { dictionary[$0] != nil }
    }

    static func activeReasoningFormat(in dictionary: [String: Any]) -> ReasoningFormat? {
        ReasoningFormat.allCases.first { dictionary[$0.rawValue] != nil }
    }

    static func isReasoningDisabled(in dictionary: [String: Any]) -> Bool {
        guard let format = activeReasoningFormat(in: dictionary) else { return false }
        switch format {
        case .reasoning:
            guard let reasoning = dictionary["reasoning"] as? [String: Any] else { return false }
            if (reasoning["effort"] as? String) == "none" { return true }
            return boolValue(reasoning["enabled"]) == false
        case .reasoningEffort:
            return (dictionary["reasoning_effort"] as? String) == "none"
        case .thinking:
            let thinking = dictionary["thinking"] as? [String: Any]
            return (thinking?["type"] as? String) == "disabled"
        case .enableThinking:
            return boolValue(dictionary["enable_thinking"]) == false
        case .thinkingMode:
            let mode = dictionary["thinking_mode"] as? [String: Any]
            return (mode?["type"] as? String) == "disabled"
        }
    }

    static func activeReasoningEffort(in dictionary: [String: Any]) -> ReasoningEffort? {
        guard !isReasoningDisabled(in: dictionary) else { return nil }
        if let reasoning = dictionary["reasoning"] as? [String: Any],
           let raw = reasoning["effort"] as? String,
           let effort = ReasoningEffort(rawValue: raw)
        {
            return effort
        }
        if let raw = dictionary["reasoning_effort"] as? String,
           let effort = ReasoningEffort(rawValue: raw)
        {
            return effort
        }
        return nil
    }

    static func activeReasoningBudget(in dictionary: [String: Any]) -> Int? {
        guard !isReasoningDisabled(in: dictionary) else { return nil }
        if let reasoning = dictionary["reasoning"] as? [String: Any],
           let tokens = intValue(reasoning["max_tokens"])
        {
            return tokens
        }
        if let thinking = dictionary["thinking"] as? [String: Any],
           let tokens = intValue(thinking["budget_tokens"])
        {
            return tokens
        }
        if let tokens = intValue(dictionary["thinking_budget"]) {
            return tokens
        }
        return nil
    }

    static func activeReasoningBudgetPreset(in dictionary: [String: Any]) -> ReasoningBudget? {
        guard let tokens = activeReasoningBudget(in: dictionary) else { return nil }
        return ReasoningBudget(rawValue: tokens)
    }

    static func clearReasoning(in dictionary: inout [String: Any]) {
        for key in allReasoningKeys {
            dictionary.removeValue(forKey: key)
        }
    }

    static func toggleDisableReasoning(in dictionary: inout [String: Any]) {
        if isReasoningDisabled(in: dictionary) {
            clearReasoning(in: &dictionary)
        } else {
            disableReasoning(in: &dictionary)
        }
    }

    static func disableReasoning(in dictionary: inout [String: Any]) {
        let format = activeReasoningFormat(in: dictionary) ?? .reasoning
        var preservedReasoning = dictionary["reasoning"] as? [String: Any] ?? [:]
        var preservedThinking = dictionary["thinking"] as? [String: Any] ?? [:]
        var preservedThinkingMode = dictionary["thinking_mode"] as? [String: Any] ?? [:]

        clearReasoning(in: &dictionary)

        switch format {
        case .reasoning:
            preservedReasoning.removeValue(forKey: "max_tokens")
            preservedReasoning.removeValue(forKey: "enabled")
            preservedReasoning["effort"] = "none"
            dictionary["reasoning"] = preservedReasoning
        case .reasoningEffort:
            dictionary["reasoning_effort"] = "none"
        case .thinking:
            preservedThinking.removeValue(forKey: "budget_tokens")
            preservedThinking["type"] = "disabled"
            dictionary["thinking"] = preservedThinking
        case .enableThinking:
            dictionary["enable_thinking"] = false
        case .thinkingMode:
            preservedThinkingMode["type"] = "disabled"
            dictionary["thinking_mode"] = preservedThinkingMode
        }
    }

    static func setReasoningEffort(_ effort: ReasoningEffort, in dictionary: inout [String: Any]) {
        let currentFormat = activeReasoningFormat(in: dictionary)
        var preservedReasoning = currentFormat == .reasoning
            ? (dictionary["reasoning"] as? [String: Any] ?? [:])
            : [:]

        clearReasoning(in: &dictionary)

        if currentFormat == .reasoningEffort {
            dictionary["reasoning_effort"] = effort.rawValue
        } else {
            preservedReasoning.removeValue(forKey: "max_tokens")
            preservedReasoning.removeValue(forKey: "enabled")
            preservedReasoning["effort"] = effort.rawValue
            dictionary["reasoning"] = preservedReasoning
        }
    }

    static func setReasoningBudget(_ budget: ReasoningBudget, in dictionary: inout [String: Any]) {
        setReasoningBudget(tokens: budget.rawValue, in: &dictionary)
    }

    static func setReasoningBudget(tokens: Int, in dictionary: inout [String: Any]) {
        let currentFormat = activeReasoningFormat(in: dictionary)
        var preservedReasoning = currentFormat == .reasoning
            ? (dictionary["reasoning"] as? [String: Any] ?? [:])
            : [:]
        var preservedThinking = currentFormat == .thinking
            ? (dictionary["thinking"] as? [String: Any] ?? [:])
            : [:]
        var preservedThinkingMode = currentFormat == .thinkingMode
            ? (dictionary["thinking_mode"] as? [String: Any] ?? [:])
            : [:]

        clearReasoning(in: &dictionary)

        switch currentFormat {
        case .thinking:
            preservedThinking["type"] = "enabled"
            preservedThinking["budget_tokens"] = tokens
            dictionary["thinking"] = preservedThinking
        case .enableThinking:
            dictionary["enable_thinking"] = true
            dictionary["thinking_budget"] = tokens
        case .thinkingMode:
            preservedThinkingMode["type"] = "enabled"
            dictionary["thinking_mode"] = preservedThinkingMode
            dictionary["thinking_budget"] = tokens
        case .reasoning, .reasoningEffort, .none:
            preservedReasoning.removeValue(forKey: "effort")
            preservedReasoning.removeValue(forKey: "enabled")
            preservedReasoning["max_tokens"] = tokens
            dictionary["reasoning"] = preservedReasoning
        }
    }

    static func setReasoningFormat(_ target: ReasoningFormat, in dictionary: inout [String: Any]) {
        let wasDisabled = isReasoningDisabled(in: dictionary)
        let currentEffort = activeReasoningEffort(in: dictionary)
        let currentBudget = activeReasoningBudget(in: dictionary)

        clearReasoning(in: &dictionary)

        switch target {
        case .reasoning:
            if wasDisabled {
                dictionary["reasoning"] = ["effort": "none"]
            } else if let currentEffort {
                dictionary["reasoning"] = ["effort": currentEffort.rawValue]
            } else if let currentBudget {
                dictionary["reasoning"] = ["max_tokens": currentBudget]
            } else {
                dictionary["reasoning"] = ["enabled": true]
            }
        case .reasoningEffort:
            if wasDisabled {
                dictionary["reasoning_effort"] = "none"
            } else if let currentEffort {
                dictionary["reasoning_effort"] = currentEffort.rawValue
            } else {
                dictionary["reasoning_effort"] = ReasoningEffort.medium.rawValue
            }
        case .thinking:
            if wasDisabled {
                dictionary["thinking"] = ["type": "disabled"]
            } else if let currentBudget {
                dictionary["thinking"] = [
                    "type": "enabled",
                    "budget_tokens": currentBudget,
                ]
            } else {
                dictionary["thinking"] = ["type": "enabled"]
            }
        case .enableThinking:
            if wasDisabled {
                dictionary["enable_thinking"] = false
            } else if let currentBudget {
                dictionary["enable_thinking"] = true
                dictionary["thinking_budget"] = currentBudget
            } else {
                dictionary["enable_thinking"] = true
            }
        case .thinkingMode:
            if wasDisabled {
                dictionary["thinking_mode"] = ["type": "disabled"]
            } else if let currentBudget {
                dictionary["thinking_mode"] = ["type": "enabled"]
                dictionary["thinking_budget"] = currentBudget
            } else {
                dictionary["thinking_mode"] = ["type": "enabled"]
            }
        }
    }
}

// MARK: - Sampling State & Mutations

extension BodyFieldsPreset {
    static func isSamplingParameterActive(_ parameter: SamplingParameter, in dictionary: [String: Any]) -> Bool {
        dictionary[parameter.rawValue] != nil
    }

    static func toggleSamplingParameter(_ parameter: SamplingParameter, in dictionary: inout [String: Any]) {
        if isSamplingParameterActive(parameter, in: dictionary) {
            dictionary.removeValue(forKey: parameter.rawValue)
        } else {
            dictionary[parameter.rawValue] = parameter.defaultValue
        }
    }
}

// MARK: - Provider State & Mutations

extension BodyFieldsPreset {
    static func isProviderOptionActive(_ option: ProviderOption, in dictionary: [String: Any]) -> Bool {
        guard let provider = dictionary["provider"] as? [String: Any] else { return false }
        switch option {
        case .denyDataCollection:
            return (provider["data_collection"] as? String) == "deny"
        case .zeroDataRetention:
            return boolValue(provider["zdr"]) == true
        case .providerOrder:
            return provider["order"] != nil
        }
    }

    static func toggleProviderOption(_ option: ProviderOption, in dictionary: inout [String: Any]) {
        var provider = dictionary["provider"] as? [String: Any] ?? [:]

        switch option {
        case .denyDataCollection:
            if (provider["data_collection"] as? String) == "deny" {
                provider.removeValue(forKey: "data_collection")
            } else {
                provider["data_collection"] = "deny"
            }
        case .zeroDataRetention:
            if boolValue(provider["zdr"]) == true {
                provider.removeValue(forKey: "zdr")
            } else {
                provider["zdr"] = true
            }
        case .providerOrder:
            if provider["order"] != nil {
                provider.removeValue(forKey: "order")
            } else {
                provider["order"] = [String]()
            }
        }

        if provider.isEmpty {
            dictionary.removeValue(forKey: "provider")
        } else {
            dictionary["provider"] = provider
        }
    }
}

// MARK: - Modalities State & Mutations

extension BodyFieldsPreset {
    static func isModalityActive(
        direction: ModalityDirection,
        modality: ModalityValue,
        in dictionary: [String: Any],
    ) -> Bool {
        guard let values = dictionary[direction.jsonKey] as? [String] else { return false }
        return values.contains(modality.rawValue)
    }

    static func toggleModality(
        direction: ModalityDirection,
        modality: ModalityValue,
        in dictionary: inout [String: Any],
    ) {
        var values = dictionary[direction.jsonKey] as? [String] ?? []
        if values.contains(modality.rawValue) {
            values.removeAll { $0 == modality.rawValue }
        } else {
            values.append(modality.rawValue)
            values = Array(Set(values)).sorted()
        }

        if values.isEmpty {
            dictionary.removeValue(forKey: direction.jsonKey)
        } else {
            dictionary[direction.jsonKey] = values
        }
    }
}

// MARK: - Typed Value Helpers

private extension BodyFieldsPreset {
    static func boolValue(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber else { return nil }
        guard CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    static func intValue(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber else { return nil }
        guard CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let doubleValue = number.doubleValue
        guard doubleValue.isFinite, floor(doubleValue) == doubleValue else { return nil }
        return number.intValue
    }
}
