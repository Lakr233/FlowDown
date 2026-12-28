@testable import FlowDown
import Foundation
import RunestoneEditor
import Storage
import Testing
import UIKit

@MainActor
struct CloudModelEditorBodyFieldsTests {
    private func parseJSON(_ raw: String) throws -> [String: Any] { try #require(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any]) }
    private func sub(_ key: String, in dict: [String: Any]) throws -> [String: Any] { try #require(dict[key] as? [String: Any]) }

    private func mutate(_ initial: [String: Any], _ op: (inout [String: Any]) -> Void) -> [String: Any] {
        var copy = initial
        op(&copy)
        return copy
    }

    private func collectActions(from elements: [UIMenuElement]) -> [UIAction] {
        elements.flatMap { ($0 as? UIAction).map { [$0] } ?? ($0 as? UIMenu).map { collectActions(from: $0.children) } ?? [] }
    }

    @Test
    func addProviderOrder_nestsCreatesAndPreservesOrder() throws {
        let existing = mutate(["provider": ["zdr": true]]) { CloudModelEditorController.addProviderOrder(to: &$0) }
        let p1 = try sub("provider", in: existing)
        #expect(existing["order"] == nil && (p1["order"] as? [String]) == [] && (p1["zdr"] as? Bool) == true)

        let fresh = mutate(["temperature": 0.7]) { CloudModelEditorController.addProviderOrder(to: &$0) }
        let p2 = try sub("provider", in: fresh)
        #expect(fresh["order"] == nil && (fresh["temperature"] as? Double) == 0.7 && (p2["order"] as? [String]) == [])

        let kept = mutate(["provider": ["order": ["openai", "anthropic"]]]) { CloudModelEditorController.addProviderOrder(to: &$0) }
        #expect(try (sub("provider", in: kept)["order"] as? [String]) == ["openai", "anthropic"])
    }

    @Test
    func disableClearAndToggleReasoning_followEachFormat() throws {
        let d0 = mutate(["temperature": 0.7]) { BodyFieldsPreset.disableReasoning(in: &$0) }
        let r0 = try sub("reasoning", in: d0)
        #expect(r0["effort"] as? String == "none" && r0["max_tokens"] == nil && d0["temperature"] as? Double == 0.7 && BodyFieldsPreset.isReasoningDisabled(in: d0))
        #expect(BodyFieldsPreset.activeReasoningEffort(in: d0) == Optional<BodyFieldsPreset.ReasoningEffort>.none && BodyFieldsPreset.activeReasoningBudget(in: d0) == nil)

        let d1 = mutate(["reasoning": ["enabled": true, "max_tokens": 4096], "thinking_budget": 1024]) { BodyFieldsPreset.disableReasoning(in: &$0) }
        let r1 = try sub("reasoning", in: d1)
        #expect(r1["effort"] as? String == "none" && r1["max_tokens"] == nil && r1["enabled"] == nil && d1["thinking_budget"] == nil && BodyFieldsPreset.isReasoningDisabled(in: d1))

        let d2 = mutate(["reasoning_effort": "high"]) { BodyFieldsPreset.disableReasoning(in: &$0) }
        #expect(d2["reasoning_effort"] as? String == "none" && d2["reasoning"] == nil && BodyFieldsPreset.isReasoningDisabled(in: d2))

        let d3 = mutate(["thinking": ["type": "enabled", "budget_tokens": 4096]]) { BodyFieldsPreset.disableReasoning(in: &$0) }
        let t3 = try sub("thinking", in: d3)
        #expect(t3["type"] as? String == "disabled" && t3["budget_tokens"] == nil && BodyFieldsPreset.isReasoningDisabled(in: d3))

        let d4 = mutate(["enable_thinking": true, "thinking_budget": 8192]) { BodyFieldsPreset.disableReasoning(in: &$0) }
        #expect(d4["enable_thinking"] as? Bool == false && d4["thinking_budget"] == nil && BodyFieldsPreset.isReasoningDisabled(in: d4))

        let d5 = mutate(["thinking_mode": ["type": "enabled"], "thinking_budget": 2048]) { BodyFieldsPreset.disableReasoning(in: &$0) }
        #expect(try sub("thinking_mode", in: d5)["type"] as? String == "disabled" && d5["thinking_budget"] == nil && BodyFieldsPreset.isReasoningDisabled(in: d5))

        var toggled = try parseJSON(#"{"reasoning":{"effort":"none"},"temperature":0.5}"#)
        #expect(BodyFieldsPreset.isReasoningDisabled(in: toggled))
        BodyFieldsPreset.toggleDisableReasoning(in: &toggled)
        #expect(!BodyFieldsPreset.hasAnyReasoningKey(in: toggled) && toggled["reasoning"] == nil && toggled["temperature"] as? Double == 0.5)
        #expect(try BodyFieldsPreset.isReasoningDisabled(in: parseJSON(#"{"reasoning":{"enabled":false}}"#)))

        var allKeys: [String: Any] = ["reasoning": ["effort": "high"], "reasoning_effort": "high", "thinking": ["type": "enabled"], "enable_thinking": true, "thinking_mode": ["type": "enabled"], "thinking_budget": 4096, "temperature": 0.75]
        #expect(BodyFieldsPreset.hasAnyReasoningKey(in: allKeys))
        BodyFieldsPreset.clearReasoning(in: &allKeys)
        #expect(!BodyFieldsPreset.hasAnyReasoningKey(in: allKeys) && allKeys.count == 1 && allKeys["temperature"] as? Double == 0.75)
        #expect(!BodyFieldsPreset.hasAnyReasoningKey(in: [:]) && !BodyFieldsPreset.hasAnyReasoningKey(in: ["temperature": 0.75]) && BodyFieldsPreset.hasAnyReasoningKey(in: ["thinking_budget": 1024]))
    }

    @Test
    func effortAndBudget_areMutuallyExclusiveAndAdaptToFormat() throws {
        let e1 = mutate([:]) { BodyFieldsPreset.setReasoningEffort(.xhigh, in: &$0) }
        #expect(try sub("reasoning", in: e1)["effort"] as? String == "xhigh" && BodyFieldsPreset.activeReasoningEffort(in: e1) == .xhigh)

        let e2 = mutate(["thinking": ["type": "enabled", "budget_tokens": 4096]]) { BodyFieldsPreset.setReasoningEffort(.low, in: &$0) }
        let r2 = try sub("reasoning", in: e2)
        #expect(e2["thinking"] == nil && r2["effort"] as? String == "low" && r2["max_tokens"] == nil)

        let e3 = mutate(["reasoning": ["max_tokens": 8192]]) { BodyFieldsPreset.setReasoningEffort(.medium, in: &$0) }
        let r3 = try sub("reasoning", in: e3)
        #expect(r3["effort"] as? String == "medium" && r3["max_tokens"] == nil)

        let e4 = mutate(["reasoning_effort": "low"]) { BodyFieldsPreset.setReasoningEffort(.high, in: &$0) }
        #expect(e4["reasoning_effort"] as? String == "high" && e4["reasoning"] == nil && BodyFieldsPreset.activeReasoningFormat(in: e4) == .reasoningEffort && BodyFieldsPreset.activeReasoningEffort(in: e4) == .high)

        let b1 = mutate([:]) { BodyFieldsPreset.setReasoningBudget(.tokens4096, in: &$0) }
        #expect(try sub("reasoning", in: b1)["max_tokens"] as? Int == 4096 && BodyFieldsPreset.activeReasoningBudgetPreset(in: b1) == .tokens4096)

        let b2 = mutate(["reasoning": ["effort": "high"]]) { BodyFieldsPreset.setReasoningBudget(.tokens1024, in: &$0) }
        let rb2 = try sub("reasoning", in: b2)
        #expect(rb2["max_tokens"] as? Int == 1024 && rb2["effort"] == nil)

        let b3 = mutate(["reasoning_effort": "high"]) { BodyFieldsPreset.setReasoningBudget(.tokens512, in: &$0) }
        #expect(try b3["reasoning_effort"] == nil && sub("reasoning", in: b3)["max_tokens"] as? Int == 512)

        let b4 = mutate(["thinking": ["type": "disabled"]]) { BodyFieldsPreset.setReasoningBudget(.tokens8192, in: &$0) }
        let tb4 = try sub("thinking", in: b4)
        #expect(tb4["type"] as? String == "enabled" && tb4["budget_tokens"] as? Int == 8192 && b4["thinking_budget"] == nil && BodyFieldsPreset.activeReasoningBudgetPreset(in: b4) == .tokens8192)

        let b5 = mutate(["enable_thinking": false]) { BodyFieldsPreset.setReasoningBudget(.tokens4096, in: &$0) }
        #expect(b5["enable_thinking"] as? Bool == true && b5["thinking_budget"] as? Int == 4096)

        let b6 = mutate(["thinking_mode": ["type": "disabled"]]) { BodyFieldsPreset.setReasoningBudget(.tokens1024, in: &$0) }
        #expect(try sub("thinking_mode", in: b6)["type"] as? String == "enabled" && b6["thinking_budget"] as? Int == 1024)
    }

    @Test
    func setReasoningFormat_migratesDisabledEffortBudgetAndFallbacks() throws {
        var d: [String: Any] = ["reasoning": ["effort": "none"]]
        BodyFieldsPreset.setReasoningFormat(.reasoningEffort, in: &d)
        #expect(d["reasoning_effort"] as? String == "none" && d["reasoning"] == nil)
        BodyFieldsPreset.setReasoningFormat(.thinking, in: &d)
        #expect((d["thinking"] as? [String: Any])?["type"] as? String == "disabled" && d["reasoning_effort"] == nil)
        BodyFieldsPreset.setReasoningFormat(.enableThinking, in: &d)
        #expect(d["enable_thinking"] as? Bool == false && d["thinking"] == nil)
        BodyFieldsPreset.setReasoningFormat(.thinkingMode, in: &d)
        #expect((d["thinking_mode"] as? [String: Any])?["type"] as? String == "disabled" && d["enable_thinking"] == nil)
        BodyFieldsPreset.setReasoningFormat(.reasoning, in: &d)
        #expect((d["reasoning"] as? [String: Any])?["effort"] as? String == "none" && d["thinking_mode"] == nil)

        var e: [String: Any] = ["reasoning": ["effort": "high"]]
        BodyFieldsPreset.setReasoningFormat(.reasoningEffort, in: &e)
        #expect(e["reasoning_effort"] as? String == "high" && e["reasoning"] == nil)
        BodyFieldsPreset.setReasoningFormat(.reasoning, in: &e)
        #expect(try sub("reasoning", in: e)["effort"] as? String == "high" && e["reasoning_effort"] == nil)

        var b = try parseJSON(#"{"thinking":{"type":"enabled","budget_tokens":2048}}"#)
        BodyFieldsPreset.setReasoningFormat(.reasoning, in: &b)
        #expect((b["reasoning"] as? [String: Any])?["max_tokens"] as? Int == 2048 && b["thinking"] == nil)
        BodyFieldsPreset.setReasoningFormat(.enableThinking, in: &b)
        #expect(b["enable_thinking"] as? Bool == true && b["thinking_budget"] as? Int == 2048 && b["reasoning"] == nil)
        BodyFieldsPreset.setReasoningFormat(.thinkingMode, in: &b)
        #expect((b["thinking_mode"] as? [String: Any])?["type"] as? String == "enabled" && b["thinking_budget"] as? Int == 2048 && b["enable_thinking"] == nil)
        BodyFieldsPreset.setReasoningFormat(.thinking, in: &b)
        let tb = try sub("thinking", in: b)
        #expect(tb["type"] as? String == "enabled" && tb["budget_tokens"] as? Int == 2048 && b["thinking_budget"] == nil && b["thinking_mode"] == nil)

        #expect((mutate([:]) { BodyFieldsPreset.setReasoningFormat(.reasoning, in: &$0) }["reasoning"] as? [String: Any])?["enabled"] as? Bool == true)
        let fb1 = mutate(["thinking": ["type": "enabled", "budget_tokens": 4096]]) { BodyFieldsPreset.setReasoningFormat(.reasoningEffort, in: &$0) }
        #expect(fb1["reasoning_effort"] as? String == "medium" && fb1["thinking"] == nil)
        let fb2 = mutate(["reasoning_effort": "high"]) { BodyFieldsPreset.setReasoningFormat(.thinking, in: &$0) }
        let tfb2 = try sub("thinking", in: fb2)
        #expect(tfb2["type"] as? String == "enabled" && tfb2["budget_tokens"] == nil && fb2["reasoning_effort"] == nil)
    }

    @Test
    func samplingProviderAndModalities_toggleAndCleanUp() throws {
        #expect(!BodyFieldsPreset.SamplingParameter.allCases.map(\.rawValue).contains("top_a") && BodyFieldsPreset.SamplingParameter.seed.defaultValue as? Int == 42)
        #expect(BodyFieldsPreset.SamplingParameter.coreCases == [.temperature, .topP, .maxTokens])
        #expect(BodyFieldsPreset.SamplingParameter.advancedCases == [.topK, .minP, .presencePenalty, .frequencyPenalty, .repetitionPenalty, .seed])

        var s: [String: Any] = [:]
        BodyFieldsPreset.toggleSamplingParameter(.temperature, in: &s)
        #expect(s["temperature"] as? Double == 0.75 && BodyFieldsPreset.isSamplingParameterActive(.temperature, in: s))
        BodyFieldsPreset.toggleSamplingParameter(.temperature, in: &s)
        #expect(s["temperature"] == nil && !BodyFieldsPreset.isSamplingParameterActive(.temperature, in: s))
        BodyFieldsPreset.toggleSamplingParameter(.seed, in: &s)
        #expect(s["seed"] as? Int == 42)
        BodyFieldsPreset.toggleSamplingParameter(.seed, in: &s)
        #expect(s.isEmpty)

        var p: [String: Any] = [:]
        for opt: BodyFieldsPreset.ProviderOption in [.denyDataCollection, .zeroDataRetention, .providerOrder] {
            BodyFieldsPreset.toggleProviderOption(opt, in: &p)
            #expect(BodyFieldsPreset.isProviderOptionActive(opt, in: p))
        }
        let provider = try sub("provider", in: p)
        #expect(provider["data_collection"] as? String == "deny" && provider["zdr"] as? Bool == true && provider["order"] as? [String] == [])
        BodyFieldsPreset.toggleProviderOption(.denyDataCollection, in: &p)
        #expect(p["provider"] != nil)
        BodyFieldsPreset.toggleProviderOption(.zeroDataRetention, in: &p)
        #expect(p["provider"] != nil)
        BodyFieldsPreset.toggleProviderOption(.providerOrder, in: &p)
        #expect(p["provider"] == nil)

        var nonMatch = try parseJSON(#"{"provider":{"data_collection":"allow","zdr":false}}"#)
        #expect(!BodyFieldsPreset.isProviderOptionActive(.denyDataCollection, in: nonMatch) && !BodyFieldsPreset.isProviderOptionActive(.zeroDataRetention, in: nonMatch))
        BodyFieldsPreset.toggleProviderOption(.denyDataCollection, in: &nonMatch)
        BodyFieldsPreset.toggleProviderOption(.zeroDataRetention, in: &nonMatch)
        #expect(BodyFieldsPreset.isProviderOptionActive(.denyDataCollection, in: nonMatch) && BodyFieldsPreset.isProviderOptionActive(.zeroDataRetention, in: nonMatch))

        var m: [String: Any] = [:]
        BodyFieldsPreset.toggleModality(direction: .input, modality: .text, in: &m)
        BodyFieldsPreset.toggleModality(direction: .input, modality: .image, in: &m)
        #expect(m["modalities"] as? [String] == ["image", "text"] && BodyFieldsPreset.isModalityActive(direction: .input, modality: .text, in: m) && BodyFieldsPreset.isModalityActive(direction: .input, modality: .image, in: m))
        BodyFieldsPreset.toggleModality(direction: .input, modality: .text, in: &m)
        #expect(m["modalities"] as? [String] == ["image"])
        BodyFieldsPreset.toggleModality(direction: .input, modality: .image, in: &m)
        #expect(m["modalities"] == nil)
        BodyFieldsPreset.toggleModality(direction: .output, modality: .image, in: &m)
        #expect(m["output_modalities"] as? [String] == ["image"])
        BodyFieldsPreset.toggleModality(direction: .output, modality: .image, in: &m)
        #expect(m["output_modalities"] == nil)
    }

    @Test
    func bodyFieldsMenu_unconfiguredAndConfiguredStructure() throws {
        let empty = CloudModelEditorController.buildBodyFieldsMenuElements(dictionary: [:], apply: { _ in })
        #expect(try empty.map { try #require($0 as? UIMenu) }.map(\.title) == [String(localized: "Reasoning"), String(localized: "Sampling"), String(localized: "Provider"), String(localized: "Modalities")])

        let emptyActions = collectActions(from: empty)
        #expect(!emptyActions.isEmpty && !emptyActions.contains { $0.title == String(localized: "Clear Reasoning") })
        for action in emptyActions {
            #expect(action.image == nil && !action.attributes.contains(.disabled) && !action.title.contains("•") && !action.title.contains("·"))
            if let subtitle = action.subtitle { #expect(!subtitle.contains("•") && !subtitle.contains("·")) }
        }

        let configured = CloudModelEditorController.buildBodyFieldsMenuElements(dictionary: ["reasoning": ["effort": "high"], "temperature": 0.75, "provider": ["zdr": true], "modalities": ["text"]], apply: { _ in })
        let actions = collectActions(from: configured)
        #expect(try #require(actions.first { $0.title == String(localized: "Clear Reasoning") }).attributes.contains(.destructive))
        for title in [String(localized: "High"), "reasoning", "temperature", String(localized: "Zero Data Retention")] {
            #expect(try #require(actions.first { $0.title == title }).state == .on)
        }
        let inputMenu = try #require((configured[3] as? UIMenu)?.children.first as? UIMenu)
        #expect(try #require(inputMenu.children.first as? UIAction).state == .on)
    }
}

@MainActor
struct CloudModelProviderPresetTests {
    @Test
    func allPresets_validateCatalogFormatsModelsCopyAndMenus() throws {
        let presets = CloudModelProviderPreset.all
        #expect(presets.count == 21 && Set(presets.map(\.id)).count == 21 && Set(presets.map(\.name)).count == 21 && Set(presets.map(\.endpoint)).count == 21)

        let required = ["OpenAI", "Anthropic", "Google Gemini", "xAI", "DeepSeek", "Kimi", "MiniMax", "GLM", "Qwen", "Mistral AI", "Cohere", "Perplexity", "OpenRouter", "TrustedRouter", "Vercel AI Gateway", "Fireworks AI", "Together AI", "Groq", "Cerebras", "DeepInfra", "SiliconFlow"]
        let names = Set(presets.map(\.name))
        for name in required { #expect(names.contains(name), "Missing required preset: \(name)") }

        let forbidden = [["api", "key"].joined(separator: " "), ["api", "密钥"].joined(separator: " ")]
        func checkCopy(_ value: String) {
            let lowered = value.lowercased()
            #expect(!forbidden.contains { lowered.contains($0) } && !value.contains("·") && !value.contains("•"))
        }

        for preset in presets {
            let url = try #require(URL(string: preset.endpoint))
            #expect(!preset.id.isEmpty && !preset.name.isEmpty && url.scheme == "https" && !(url.host ?? "").isEmpty)
            #expect(CloudModel.ResponseFormat.inferredFormat(fromEndpoint: preset.endpoint) == preset.responseFormat && preset.modelListEndpoint == preset.responseFormat.defaultModelListEndpoint)
            let model = preset.makeCloudModel(deviceId: "unit-test-device")
            #expect(model.deviceId == "unit-test-device" && model.endpoint == preset.endpoint && model.response_format == preset.responseFormat && model.model_list_endpoint == preset.modelListEndpoint && model.token.isEmpty && model.model_identifier.isEmpty)
            for field in [preset.id, preset.name, preset.endpoint, preset.modelListEndpoint] { checkCopy(field) }
        }

        let addMenuItems = SettingController.SettingContent.ModelController().createAddModelMenuItems()
        let cloudMenu = try #require(addMenuItems.first as? UIMenu)
        // Local models offer one download entry (Hugging Face or ModelScope inside); Ollama and LM Studio shortcuts are gone.
        #expect(addMenuItems.count == 3)
        let localMenu = try #require(addMenuItems[1] as? UIMenu)
        #expect(localMenu.title == String(localized: "Local Model") && localMenu.options.contains(.displayInline))
        let localActions = try localMenu.children.map { try #require($0 as? UIAction) }
        #expect(localActions.map(\.title) == [String(localized: "Download Model")] && localActions.first?.image == UIImage(systemName: "icloud.and.arrow.down"))
        func allTitles(_ elements: [UIMenuElement]) -> [String] {
            elements.flatMap { element -> [String] in
                if let menu = element as? UIMenu { return [menu.title.lowercased()] + allTitles(menu.children) }
                return [(element as? UIAction)?.title.lowercased() ?? ""]
            }
        }
        let everyTitle = allTitles(addMenuItems)
        #expect(!everyTitle.contains { $0.contains("ollama") || $0.contains("lm studio") || $0.contains("hugging face") })
        let importMenu = try #require(addMenuItems[2] as? UIMenu)
        #expect(importMenu.title == String(localized: "Import Model") && importMenu.children.count == 1)
        #expect(cloudMenu.options.contains(.displayInline) && cloudMenu.children.count == 3)
        let emptyAction = try #require(cloudMenu.children.first as? UIAction)
        #expect(emptyAction.title == String(localized: "Empty Model") && emptyAction.image == UIImage(systemName: "square.dashed"))
        let externalMenu = try #require(cloudMenu.children[1] as? UIMenu)
        #expect(externalMenu.title == String(localized: "External Provider") && externalMenu.image == UIImage(systemName: "cloud") && !externalMenu.options.contains(.displayInline))
        let providerActions = try externalMenu.children.map { try #require($0 as? UIAction) }
        #expect(providerActions.count == 21 && providerActions.map(\.title) == presets.map(\.name) && providerActions.allSatisfy { $0.image == nil })
        let subscriptionMenu = try #require(cloudMenu.children.last as? UIMenu)
        #expect(subscriptionMenu.title == String(localized: "Use Existing Subscription") && subscriptionMenu.image == UIImage(systemName: "person.crop.circle"))
        let subscriptionActions = try subscriptionMenu.children.map { try #require($0 as? UIAction) }
        #expect(subscriptionActions.map(\.title) == ["ChatGPT", "OpenRouter", "Kimi Code", "OpenCode Go"])
        #expect(subscriptionActions.allSatisfy { $0.image != nil })
        for (action, provider) in zip(subscriptionActions, SubscriptionProvider.allCases) {
            #expect(action.title == provider.title && action.image == provider.page.icon)
        }
        for title in [emptyAction.title, externalMenu.title, subscriptionMenu.title] + providerActions.map(\.title) + subscriptionActions.map(\.title) { checkCopy(title) }
    }

    @Test
    func editorAndFilterBarItems_usePlainIconsAndTint() {
        let editor = CloudModelEditorController(identifier: "preset-test-model", presentAuthorizationOnAppear: true)
        editor.loadViewIfNeeded()
        #expect(editor.tokenInfoView != nil && editor.actionsBarItem.image == UIImage(systemName: "ellipsis") && editor.actionsBarItem.image != UIImage(systemName: "ellipsis.circle"))

        func checkFilter(_ item: UIBarButtonItem, active: Bool) {
            #expect(item.image == UIImage(systemName: "line.3.horizontal.decrease"))
            #expect(item.image != UIImage(systemName: active ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle"))
            #expect(item.tintColor == (active ? .accent : nil))
        }

        let modelController = SettingController.SettingContent.ModelController()
        let original = (modelController.showCloudModels, modelController.showLocalModels)
        defer { (modelController.showCloudModels, modelController.showLocalModels) = original }
        (modelController.showCloudModels, modelController.showLocalModels) = (true, true)
        modelController.updateFilterIcon()
        checkFilter(modelController.filterBarItem, active: false)
        modelController.showCloudModels = false
        modelController.updateFilterIcon()
        checkFilter(modelController.filterBarItem, active: true)

        let eval = EvaluationStatusController(session: EvaluationSession(options: EvaluationOptions(modelIdentifier: "test-model", manifesets: [EvaluationManifest(title: "Test", description: "", suites: [])])))
        eval.setupNavigation()
        checkFilter(eval.filterBarItem, active: false)
        eval.applyOutcomeFilter(.pass)
        checkFilter(eval.filterBarItem, active: true)
        eval.applyOutcomeFilter(nil)
        checkFilter(eval.filterBarItem, active: false)
    }

    @Test
    func evaluate_pushesAssistantOntoCallerNavigationStack() throws {
        let editor = CloudModelEditorController(identifier: "preset-test-model")
        let settings = UINavigationController(rootViewController: UIViewController())
        settings.pushViewController(editor, animated: false)
        EvaluationController.begin(controller: editor, model: "test-model")
        let assistant = try #require(settings.topViewController as? EvaluationAssistantController)
        #expect(assistant.identifier == "test-model" && settings.viewControllers.count == 3 && settings.viewControllers[1] === editor)
        #expect(editor.presentedViewController == nil && settings.presentedViewController == nil)
    }
}

@MainActor
struct CloudModelEditorServerModelListTests {
    typealias Loader = CloudModelEditorController.ServerModelListLoader

    @MainActor
    private final class FetchSpy {
        private(set) var identifiers: [String] = []
        private var completions: [@MainActor ([String]) -> Void] = []
        func fetch(_ id: String, completion: @escaping @MainActor ([String]) -> Void) {
            identifiers.append(id)
            completions.append(completion)
        }
        func complete(_ index: Int, with list: [String]) { completions[index](list) }
    }

    private func makeLoader() -> (Loader, FetchSpy) {
        let spy = FetchSpy()
        return (Loader { id, completion in spy.fetch(id, completion: { completion($0) }) }, spy)
    }

    private func makeRequest(endpoint: String = "https://api.example.com/v1/chat/completions", token: String = "token") -> Loader.Request {
        .init(modelID: "model", endpoint: endpoint, modelListEndpoint: "$INFERENCE_ENDPOINT$/../../models", token: token, headers: [:])
    }

    @Test
    func serverModelListLoader_deduplicatesRefreshesIgnoresStaleAndHandlesTokenOrSyncEmpty() {
        let (l1, s1) = makeLoader()
        let req = makeRequest()
        #expect(l1.load(req) == .loading && s1.identifiers == ["model"] && l1.load(req) == .loading && s1.identifiers.count == 1)
        s1.complete(0, with: ["a/x", "b"])
        #expect(l1.load(req) == .loaded(["a/x", "b"]) && s1.identifiers.count == 2)

        let (l2, s2) = makeLoader()
        let (old, fresh) = (makeRequest(endpoint: "https://old.example.com/v1/chat/completions"), makeRequest(endpoint: "https://new.example.com/v1/chat/completions"))
        _ = l2.load(old)
        #expect(l2.load(fresh) == .loading && s2.identifiers.count == 2)
        s2.complete(0, with: ["old"])
        #expect(l2.load(fresh) == .loading && s2.identifiers.count == 2)
        s2.complete(1, with: ["new"])
        #expect(l2.load(fresh) == .loaded(["new"]))

        let (l3, s3) = makeLoader()
        _ = l3.load(makeRequest(token: "old-token"))
        s3.complete(0, with: ["cached"])
        #expect(l3.load(makeRequest(token: "new-token")) == .loading)
        #expect(Loader { _, completion in completion([]) }.load(req) == .loaded([]))
    }
}

@MainActor
struct CodeAndJsonEditorTests {
    private func requireRunestoneResources() throws {
        let frameworks = try #require(Bundle.main.privateFrameworksURL)
        let bundle = try #require(Bundle(url: frameworks.appendingPathComponent("Runestone.framework")), "Runestone.framework is not embedded in \(frameworks.path)")
        try #require(bundle.url(forResource: "Assets", withExtension: "car") != nil, "Runestone.framework has no compiled theme colors")
        let files = FileManager.default.enumerator(at: bundle.bundleURL, includingPropertiesForKeys: nil)
        try #require(files?.contains { ($0 as? URL)?.pathExtension == "scm" } ?? false, "Runestone.framework has no Tree-sitter query files")
    }

    @Test(arguments: ["json", "markdown", "swift", "python"])
    func treeSitterLanguage_loadsHighlightsQuery(identifier: String) throws {
        try requireRunestoneResources()
        #expect(try #require(TreeSitterLanguage.language(withIdentifier: identifier)).highlightsQuery != nil)
    }

    @Test
    func runestoneResources_themeHighlighterAndJsonEditorWork() throws {
        try requireRunestoneResources()
        #expect(TomorrowTheme().textColor(for: "string") != nil)

        let highlighted = StringSyntaxHighlighter(theme: TomorrowTheme(), language: .json).syntaxHighlight(#"{"key": "value", "count": 1}"#)
        var colors: Set<UIColor> = []
        highlighted.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: highlighted.length)) { value, _, _ in
            if let color = value as? UIColor { colors.insert(color) }
        }
        #expect(colors.count > 1)

        let controller = JsonEditorController(text: #"{"key": 1}"#)
        controller.loadViewIfNeeded()
        #expect(controller.textView.text == #"{"key": 1}"#)
    }

    @Test
    func jsonEditorApplying_validatesRejectsAndMerges() throws {
        var didApplyPreset = false
        #expect(throws: (any Error).self) {
            _ = try JsonEditorController.applying({
                didApplyPreset = true
                $0["temperature"] = 0.7
            }, to: #"{"provider": {"order": ["a"]}, "top_p": 0.9,"#)
        }
        #expect(!didApplyPreset)

        do {
            let result = try JsonEditorController.applying({ $0["temperature"] = 0.7 }, to: "[1]")
            Issue.record("Expected a non-object root to throw, got \(result).")
        } catch {
            #expect((error as NSError).domain == "JSONValidation")
        }

        let merged = try JsonEditorController.applying({ $0["temperature"] = 0.7 }, to: #"{"a":1}"#)
        #expect(merged["a"] as? Int == 1 && merged["temperature"] as? Double == 0.7)
        let fromEmpty = try JsonEditorController.applying({ $0["temperature"] = 0.7 }, to: "  \n")
        #expect(fromEmpty.count == 1 && fromEmpty["temperature"] as? Double == 0.7)
    }
}
