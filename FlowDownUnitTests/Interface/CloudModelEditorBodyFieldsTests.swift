@testable import FlowDown
import Foundation
import Testing
import UIKit

@MainActor
struct CloudModelEditorBodyFieldsTests {
    // MARK: - Legacy addProviderOrder compatibility

    @Test
    func addProviderOrder_existingProvider_nestsOrderUnderProvider() throws {
        var dictionary: [String: Any] = ["provider": ["zdr": true]]

        CloudModelEditorController.addProviderOrder(to: &dictionary)

        #expect(dictionary["order"] == nil)
        let provider = try #require(dictionary["provider"] as? [String: Any])
        #expect((provider["order"] as? [String]) == [])
        #expect((provider["zdr"] as? Bool) == true)
    }

    @Test
    func addProviderOrder_noProvider_createsProviderWithOrder() throws {
        var dictionary: [String: Any] = ["temperature": 0.7]

        CloudModelEditorController.addProviderOrder(to: &dictionary)

        #expect(dictionary["order"] == nil)
        #expect((dictionary["temperature"] as? Double) == 0.7)
        let provider = try #require(dictionary["provider"] as? [String: Any])
        #expect((provider["order"] as? [String]) == [])
    }

    @Test
    func addProviderOrder_existingOrder_keepsOrder() throws {
        var dictionary: [String: Any] = ["provider": ["order": ["openai", "anthropic"]]]

        CloudModelEditorController.addProviderOrder(to: &dictionary)

        let provider = try #require(dictionary["provider"] as? [String: Any])
        #expect((provider["order"] as? [String]) == ["openai", "anthropic"])
    }

    // MARK: - Reasoning: Disable & Clear

    @Test
    func disableReasoning_unconfigured_writesReasoningEffortNone() throws {
        var dictionary: [String: Any] = ["temperature": 0.7]

        BodyFieldsPreset.disableReasoning(in: &dictionary)

        let reasoning = try #require(dictionary["reasoning"] as? [String: Any])
        #expect(reasoning["effort"] as? String == "none")
        #expect(reasoning["max_tokens"] == nil)
        #expect(dictionary["temperature"] as? Double == 0.7)
        #expect(BodyFieldsPreset.isReasoningDisabled(in: dictionary))
        #expect(BodyFieldsPreset.activeReasoningEffort(in: dictionary) == Optional<BodyFieldsPreset.ReasoningEffort>.none)
        #expect(BodyFieldsPreset.activeReasoningBudget(in: dictionary) == nil)
    }

    @Test
    func disableReasoning_followsEachFormatAndStripsBudget() throws {
        var reasoningDict: [String: Any] = [
            "reasoning": ["enabled": true, "max_tokens": 4096],
            "thinking_budget": 1024,
        ]
        BodyFieldsPreset.disableReasoning(in: &reasoningDict)
        let reasoning = try #require(reasoningDict["reasoning"] as? [String: Any])
        #expect(reasoning["effort"] as? String == "none")
        #expect(reasoning["max_tokens"] == nil)
        #expect(reasoning["enabled"] == nil)
        #expect(reasoningDict["thinking_budget"] == nil)
        #expect(BodyFieldsPreset.isReasoningDisabled(in: reasoningDict))

        var effortDict: [String: Any] = ["reasoning_effort": "high"]
        BodyFieldsPreset.disableReasoning(in: &effortDict)
        #expect(effortDict["reasoning_effort"] as? String == "none")
        #expect(effortDict["reasoning"] == nil)
        #expect(BodyFieldsPreset.isReasoningDisabled(in: effortDict))

        var thinkingDict: [String: Any] = [
            "thinking": ["type": "enabled", "budget_tokens": 4096],
        ]
        BodyFieldsPreset.disableReasoning(in: &thinkingDict)
        let thinking = try #require(thinkingDict["thinking"] as? [String: Any])
        #expect(thinking["type"] as? String == "disabled")
        #expect(thinking["budget_tokens"] == nil)
        #expect(BodyFieldsPreset.isReasoningDisabled(in: thinkingDict))

        var enableThinkingDict: [String: Any] = [
            "enable_thinking": true,
            "thinking_budget": 8192,
        ]
        BodyFieldsPreset.disableReasoning(in: &enableThinkingDict)
        #expect(enableThinkingDict["enable_thinking"] as? Bool == false)
        #expect(enableThinkingDict["thinking_budget"] == nil)
        #expect(BodyFieldsPreset.isReasoningDisabled(in: enableThinkingDict))

        var thinkingModeDict: [String: Any] = [
            "thinking_mode": ["type": "enabled"],
            "thinking_budget": 2048,
        ]
        BodyFieldsPreset.disableReasoning(in: &thinkingModeDict)
        let mode = try #require(thinkingModeDict["thinking_mode"] as? [String: Any])
        #expect(mode["type"] as? String == "disabled")
        #expect(thinkingModeDict["thinking_budget"] == nil)
        #expect(BodyFieldsPreset.isReasoningDisabled(in: thinkingModeDict))
    }

    @Test
    func toggleDisableReasoning_whenDisabled_clearsReasoningKeys() throws {
        var dictionary = try parseJSON(#"{"reasoning":{"effort":"none"},"temperature":0.5}"#)
        #expect(BodyFieldsPreset.isReasoningDisabled(in: dictionary))

        BodyFieldsPreset.toggleDisableReasoning(in: &dictionary)

        #expect(!BodyFieldsPreset.hasAnyReasoningKey(in: dictionary))
        #expect(dictionary["reasoning"] == nil)
        #expect(dictionary["temperature"] as? Double == 0.5)
    }

    @Test
    func isReasoningDisabled_recognizesReasoningEnabledFalse() throws {
        let dictionary = try parseJSON(#"{"reasoning":{"enabled":false}}"#)
        #expect(BodyFieldsPreset.isReasoningDisabled(in: dictionary))
    }

    @Test
    func clearReasoning_removesAllReasoningKeysAndKeepsOthers() {
        var dictionary: [String: Any] = [
            "reasoning": ["effort": "high"],
            "reasoning_effort": "high",
            "thinking": ["type": "enabled"],
            "enable_thinking": true,
            "thinking_mode": ["type": "enabled"],
            "thinking_budget": 4096,
            "temperature": 0.75,
        ]

        #expect(BodyFieldsPreset.hasAnyReasoningKey(in: dictionary))
        BodyFieldsPreset.clearReasoning(in: &dictionary)

        #expect(!BodyFieldsPreset.hasAnyReasoningKey(in: dictionary))
        #expect(dictionary.count == 1)
        #expect(dictionary["temperature"] as? Double == 0.75)
    }

    @Test
    func hasAnyReasoningKey_detectsOrphanThinkingBudget() {
        #expect(!BodyFieldsPreset.hasAnyReasoningKey(in: [:]))
        #expect(!BodyFieldsPreset.hasAnyReasoningKey(in: ["temperature": 0.75]))
        #expect(BodyFieldsPreset.hasAnyReasoningKey(in: ["thinking_budget": 1024]))
    }

    // MARK: - Reasoning: Effort & Budget Mutual Exclusion

    @Test
    func setReasoningEffort_unconfiguredAndReplacesConflictingBudget() throws {
        var dictionary: [String: Any] = [:]
        BodyFieldsPreset.setReasoningEffort(.xhigh, in: &dictionary)
        var reasoning = try #require(dictionary["reasoning"] as? [String: Any])
        #expect(reasoning["effort"] as? String == "xhigh")
        #expect(BodyFieldsPreset.activeReasoningEffort(in: dictionary) == .xhigh)

        // Setting effort when thinking budget exists strips thinking and writes reasoning.effort
        var thinkingDict: [String: Any] = [
            "thinking": ["type": "enabled", "budget_tokens": 4096],
        ]
        BodyFieldsPreset.setReasoningEffort(.low, in: &thinkingDict)
        #expect(thinkingDict["thinking"] == nil)
        reasoning = try #require(thinkingDict["reasoning"] as? [String: Any])
        #expect(reasoning["effort"] as? String == "low")
        #expect(reasoning["max_tokens"] == nil)

        // Setting effort when reasoning.max_tokens exists strips max_tokens
        var budgetDict: [String: Any] = ["reasoning": ["max_tokens": 8192]]
        BodyFieldsPreset.setReasoningEffort(.medium, in: &budgetDict)
        reasoning = try #require(budgetDict["reasoning"] as? [String: Any])
        #expect(reasoning["effort"] as? String == "medium")
        #expect(reasoning["max_tokens"] == nil)
    }

    @Test
    func setReasoningEffort_preservesReasoningEffortFormat() {
        var dictionary: [String: Any] = ["reasoning_effort": "low"]

        BodyFieldsPreset.setReasoningEffort(.high, in: &dictionary)

        #expect(dictionary["reasoning_effort"] as? String == "high")
        #expect(dictionary["reasoning"] == nil)
        #expect(BodyFieldsPreset.activeReasoningFormat(in: dictionary) == .reasoningEffort)
        #expect(BodyFieldsPreset.activeReasoningEffort(in: dictionary) == .high)
    }

    @Test
    func setReasoningBudget_adaptsToFormatAndStripsConflictingEffort() throws {
        // Unconfigured -> reasoning.max_tokens
        var empty: [String: Any] = [:]
        BodyFieldsPreset.setReasoningBudget(.tokens4096, in: &empty)
        var reasoning = try #require(empty["reasoning"] as? [String: Any])
        #expect(reasoning["max_tokens"] as? Int == 4096)
        #expect(BodyFieldsPreset.activeReasoningBudgetPreset(in: empty) == .tokens4096)

        // reasoning with effort -> strips effort, writes max_tokens
        var effortReasoning: [String: Any] = ["reasoning": ["effort": "high"]]
        BodyFieldsPreset.setReasoningBudget(.tokens1024, in: &effortReasoning)
        reasoning = try #require(effortReasoning["reasoning"] as? [String: Any])
        #expect(reasoning["max_tokens"] as? Int == 1024)
        #expect(reasoning["effort"] == nil)

        // reasoning_effort -> strips reasoning_effort, falls back to reasoning.max_tokens
        var openAIEffort: [String: Any] = ["reasoning_effort": "high"]
        BodyFieldsPreset.setReasoningBudget(.tokens512, in: &openAIEffort)
        #expect(openAIEffort["reasoning_effort"] == nil)
        reasoning = try #require(openAIEffort["reasoning"] as? [String: Any])
        #expect(reasoning["max_tokens"] as? Int == 512)

        // thinking -> thinking.type=enabled + budget_tokens
        var thinkingDict: [String: Any] = ["thinking": ["type": "disabled"]]
        BodyFieldsPreset.setReasoningBudget(.tokens8192, in: &thinkingDict)
        let thinking = try #require(thinkingDict["thinking"] as? [String: Any])
        #expect(thinking["type"] as? String == "enabled")
        #expect(thinking["budget_tokens"] as? Int == 8192)
        #expect(thinkingDict["thinking_budget"] == nil)
        #expect(BodyFieldsPreset.activeReasoningBudgetPreset(in: thinkingDict) == .tokens8192)

        // enable_thinking -> enable_thinking=true + thinking_budget
        var enableDict: [String: Any] = ["enable_thinking": false]
        BodyFieldsPreset.setReasoningBudget(.tokens4096, in: &enableDict)
        #expect(enableDict["enable_thinking"] as? Bool == true)
        #expect(enableDict["thinking_budget"] as? Int == 4096)

        // thinking_mode -> thinking_mode={type:enabled} + thinking_budget
        var modeDict: [String: Any] = ["thinking_mode": ["type": "disabled"]]
        BodyFieldsPreset.setReasoningBudget(.tokens1024, in: &modeDict)
        let mode = try #require(modeDict["thinking_mode"] as? [String: Any])
        #expect(mode["type"] as? String == "enabled")
        #expect(modeDict["thinking_budget"] as? Int == 1024)
    }

    // MARK: - Reasoning: Parameter Format Migration

    @Test
    func setReasoningFormat_migratesDisabledStateAcrossAllFormats() throws {
        var dict: [String: Any] = ["reasoning": ["effort": "none"]]

        BodyFieldsPreset.setReasoningFormat(.reasoningEffort, in: &dict)
        #expect(dict["reasoning_effort"] as? String == "none")
        #expect(dict["reasoning"] == nil)

        BodyFieldsPreset.setReasoningFormat(.thinking, in: &dict)
        #expect((dict["thinking"] as? [String: Any])?["type"] as? String == "disabled")
        #expect(dict["reasoning_effort"] == nil)

        BodyFieldsPreset.setReasoningFormat(.enableThinking, in: &dict)
        #expect(dict["enable_thinking"] as? Bool == false)
        #expect(dict["thinking"] == nil)

        BodyFieldsPreset.setReasoningFormat(.thinkingMode, in: &dict)
        #expect((dict["thinking_mode"] as? [String: Any])?["type"] as? String == "disabled")
        #expect(dict["enable_thinking"] == nil)

        BodyFieldsPreset.setReasoningFormat(.reasoning, in: &dict)
        #expect((dict["reasoning"] as? [String: Any])?["effort"] as? String == "none")
        #expect(dict["thinking_mode"] == nil)
    }

    @Test
    func setReasoningFormat_migratesEffortBetweenReasoningAndReasoningEffort() throws {
        var dict: [String: Any] = ["reasoning": ["effort": "high"]]

        BodyFieldsPreset.setReasoningFormat(.reasoningEffort, in: &dict)
        #expect(dict["reasoning_effort"] as? String == "high")
        #expect(dict["reasoning"] == nil)

        BodyFieldsPreset.setReasoningFormat(.reasoning, in: &dict)
        let reasoning = try #require(dict["reasoning"] as? [String: Any])
        #expect(reasoning["effort"] as? String == "high")
        #expect(dict["reasoning_effort"] == nil)
    }

    @Test
    func setReasoningFormat_migratesBudgetAcrossBudgetCapableFormats() throws {
        var dict = try parseJSON(#"{"thinking":{"type":"enabled","budget_tokens":2048}}"#)

        BodyFieldsPreset.setReasoningFormat(.reasoning, in: &dict)
        #expect((dict["reasoning"] as? [String: Any])?["max_tokens"] as? Int == 2048)
        #expect(dict["thinking"] == nil)

        BodyFieldsPreset.setReasoningFormat(.enableThinking, in: &dict)
        #expect(dict["enable_thinking"] as? Bool == true)
        #expect(dict["thinking_budget"] as? Int == 2048)
        #expect(dict["reasoning"] == nil)

        BodyFieldsPreset.setReasoningFormat(.thinkingMode, in: &dict)
        #expect((dict["thinking_mode"] as? [String: Any])?["type"] as? String == "enabled")
        #expect(dict["thinking_budget"] as? Int == 2048)
        #expect(dict["enable_thinking"] == nil)

        BodyFieldsPreset.setReasoningFormat(.thinking, in: &dict)
        let thinking = try #require(dict["thinking"] as? [String: Any])
        #expect(thinking["type"] as? String == "enabled")
        #expect(thinking["budget_tokens"] as? Int == 2048)
        #expect(dict["thinking_budget"] == nil)
        #expect(dict["thinking_mode"] == nil)
    }

    @Test
    func setReasoningFormat_unconfiguredDefaultsAndIncompatibleStateFallback() throws {
        var dict: [String: Any] = [:]
        BodyFieldsPreset.setReasoningFormat(.reasoning, in: &dict)
        #expect((dict["reasoning"] as? [String: Any])?["enabled"] as? Bool == true)

        // Switching from budget to reasoning_effort falls back to medium
        var budgetDict: [String: Any] = ["thinking": ["type": "enabled", "budget_tokens": 4096]]
        BodyFieldsPreset.setReasoningFormat(.reasoningEffort, in: &budgetDict)
        #expect(budgetDict["reasoning_effort"] as? String == "medium")
        #expect(budgetDict["thinking"] == nil)

        // Switching from effort to thinking drops effort and enables thinking
        var effortDict: [String: Any] = ["reasoning_effort": "high"]
        BodyFieldsPreset.setReasoningFormat(.thinking, in: &effortDict)
        let thinking = try #require(effortDict["thinking"] as? [String: Any])
        #expect(thinking["type"] as? String == "enabled")
        #expect(thinking["budget_tokens"] == nil)
        #expect(effortDict["reasoning_effort"] == nil)
    }

    // MARK: - Sampling

    @Test
    func sampling_togglesDefaultsAndDropsTopAAndLegacySeed() {
        #expect(!BodyFieldsPreset.SamplingParameter.allCases.map(\.rawValue).contains("top_a"))
        #expect(BodyFieldsPreset.SamplingParameter.seed.defaultValue as? Int == 42)
        #expect(BodyFieldsPreset.SamplingParameter.coreCases == [.temperature, .topP, .maxTokens])
        #expect(BodyFieldsPreset.SamplingParameter.advancedCases == [
            .topK, .minP, .presencePenalty, .frequencyPenalty, .repetitionPenalty, .seed,
        ])

        var dict: [String: Any] = [:]
        BodyFieldsPreset.toggleSamplingParameter(.temperature, in: &dict)
        #expect(dict["temperature"] as? Double == 0.75)
        #expect(BodyFieldsPreset.isSamplingParameterActive(.temperature, in: dict))

        BodyFieldsPreset.toggleSamplingParameter(.temperature, in: &dict)
        #expect(dict["temperature"] == nil)
        #expect(!BodyFieldsPreset.isSamplingParameterActive(.temperature, in: dict))

        BodyFieldsPreset.toggleSamplingParameter(.seed, in: &dict)
        #expect(dict["seed"] as? Int == 42)
        BodyFieldsPreset.toggleSamplingParameter(.seed, in: &dict)
        #expect(dict.isEmpty)
    }

    // MARK: - Provider

    @Test
    func provider_togglesOptionsAndCleansEmptyProviderObject() throws {
        var dict: [String: Any] = [:]

        BodyFieldsPreset.toggleProviderOption(.denyDataCollection, in: &dict)
        BodyFieldsPreset.toggleProviderOption(.zeroDataRetention, in: &dict)
        BodyFieldsPreset.toggleProviderOption(.providerOrder, in: &dict)

        #expect(BodyFieldsPreset.isProviderOptionActive(.denyDataCollection, in: dict))
        #expect(BodyFieldsPreset.isProviderOptionActive(.zeroDataRetention, in: dict))
        #expect(BodyFieldsPreset.isProviderOptionActive(.providerOrder, in: dict))

        let provider = try #require(dict["provider"] as? [String: Any])
        #expect(provider["data_collection"] as? String == "deny")
        #expect(provider["zdr"] as? Bool == true)
        #expect(provider["order"] as? [String] == [])

        // Toggle each off; provider object stays until the last key is removed
        BodyFieldsPreset.toggleProviderOption(.denyDataCollection, in: &dict)
        #expect(dict["provider"] != nil)
        BodyFieldsPreset.toggleProviderOption(.zeroDataRetention, in: &dict)
        #expect(dict["provider"] != nil)
        BodyFieldsPreset.toggleProviderOption(.providerOrder, in: &dict)
        #expect(dict["provider"] == nil)
    }

    @Test
    func provider_nonMatchingValuesAreInactiveAndOverwrittenOnToggle() throws {
        var dict = try parseJSON(#"{"provider":{"data_collection":"allow","zdr":false}}"#)
        #expect(!BodyFieldsPreset.isProviderOptionActive(.denyDataCollection, in: dict))
        #expect(!BodyFieldsPreset.isProviderOptionActive(.zeroDataRetention, in: dict))

        BodyFieldsPreset.toggleProviderOption(.denyDataCollection, in: &dict)
        BodyFieldsPreset.toggleProviderOption(.zeroDataRetention, in: &dict)

        #expect(BodyFieldsPreset.isProviderOptionActive(.denyDataCollection, in: dict))
        #expect(BodyFieldsPreset.isProviderOptionActive(.zeroDataRetention, in: dict))
    }

    // MARK: - Modalities

    @Test
    func modalities_togglesInputAndOutputAndRemovesEmptyKey() {
        var dict: [String: Any] = [:]

        BodyFieldsPreset.toggleModality(direction: .input, modality: .text, in: &dict)
        BodyFieldsPreset.toggleModality(direction: .input, modality: .image, in: &dict)
        #expect(dict["modalities"] as? [String] == ["image", "text"])
        #expect(BodyFieldsPreset.isModalityActive(direction: .input, modality: .text, in: dict))
        #expect(BodyFieldsPreset.isModalityActive(direction: .input, modality: .image, in: dict))

        BodyFieldsPreset.toggleModality(direction: .input, modality: .text, in: &dict)
        #expect(dict["modalities"] as? [String] == ["image"])
        BodyFieldsPreset.toggleModality(direction: .input, modality: .image, in: &dict)
        #expect(dict["modalities"] == nil)

        BodyFieldsPreset.toggleModality(direction: .output, modality: .image, in: &dict)
        #expect(dict["output_modalities"] as? [String] == ["image"])
        BodyFieldsPreset.toggleModality(direction: .output, modality: .image, in: &dict)
        #expect(dict["output_modalities"] == nil)
    }

    // MARK: - UIMenu Structure & Design Principles

    @Test
    func bodyFieldsMenu_unconfiguredStructure_minimalIconsNoDisabledRowsNoMiddleDots() throws {
        let elements = CloudModelEditorController.buildBodyFieldsMenuElements(
            dictionary: [:],
            apply: { _ in },
        )

        #expect(elements.count == 4)
        let topMenus = try elements.map { try #require($0 as? UIMenu) }
        #expect(topMenus.map(\.title) == [
            String(localized: "Reasoning"),
            String(localized: "Sampling"),
            String(localized: "Provider"),
            String(localized: "Modalities"),
        ])

        let allActions = collectActions(from: elements)
        #expect(!allActions.isEmpty)
        for action in allActions {
            #expect(action.image == nil, "Leaf action '\(action.title)' should not have a decorative icon")
            #expect(!action.attributes.contains(.disabled), "No disabled placeholder rows allowed")
            #expect(!action.title.contains("•") && !action.title.contains("·"))
            if let subtitle = action.subtitle {
                #expect(!subtitle.contains("•") && !subtitle.contains("·"))
            }
        }

        // Clear Reasoning is hidden when unconfigured
        #expect(!allActions.contains { $0.title == String(localized: "Clear Reasoning") })
    }

    @Test
    func bodyFieldsMenu_configuredState_showsCheckmarksAndDestructiveClear() throws {
        let dictionary: [String: Any] = [
            "reasoning": ["effort": "high"],
            "temperature": 0.75,
            "provider": ["zdr": true],
            "modalities": ["text"],
        ]

        let elements = CloudModelEditorController.buildBodyFieldsMenuElements(
            dictionary: dictionary,
            apply: { _ in },
        )

        let allActions = collectActions(from: elements)
        let clearAction = try #require(allActions.first { $0.title == String(localized: "Clear Reasoning") })
        #expect(clearAction.attributes.contains(.destructive))

        let highAction = try #require(allActions.first { $0.title == String(localized: "High") })
        #expect(highAction.state == .on)

        let formatAction = try #require(allActions.first { $0.title == "reasoning" })
        #expect(formatAction.state == .on)

        let tempAction = try #require(allActions.first { $0.title == "temperature" })
        #expect(tempAction.state == .on)

        let zdrAction = try #require(allActions.first { $0.title == String(localized: "Zero Data Retention") })
        #expect(zdrAction.state == .on)

        let modalitiesMenu = try #require(elements[3] as? UIMenu)
        let inputMenu = try #require(modalitiesMenu.children.first as? UIMenu)
        let inputTextAction = try #require(inputMenu.children.first as? UIAction)
        #expect(inputTextAction.state == .on)
    }

    // MARK: - Helpers

    private func parseJSON(_ raw: String) throws -> [String: Any] {
        let object = try JSONSerialization.jsonObject(with: Data(raw.utf8))
        return try #require(object as? [String: Any])
    }

    private func collectActions(from elements: [UIMenuElement]) -> [UIAction] {
        var result: [UIAction] = []
        for element in elements {
            if let action = element as? UIAction {
                result.append(action)
            } else if let menu = element as? UIMenu {
                result.append(contentsOf: collectActions(from: menu.children))
            }
        }
        return result
    }
}
