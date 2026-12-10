@testable import FlowDown
import Foundation
import Storage
import Testing
import UIKit

@MainActor
struct CloudModelProviderPresetTests {
    @Test
    func allPresets_containsExactly20UniqueHTTPSPresets() throws {
        let presets = CloudModelProviderPreset.all
        #expect(presets.count == 20)

        let ids = Set(presets.map(\.id))
        let names = Set(presets.map(\.name))
        let endpoints = Set(presets.map(\.endpoint))
        #expect(ids.count == 20)
        #expect(names.count == 20)
        #expect(endpoints.count == 20)

        for preset in presets {
            #expect(!preset.id.isEmpty)
            #expect(!preset.name.isEmpty)
            let url = try #require(URL(string: preset.endpoint))
            #expect(url.scheme == "https")
            #expect(!(url.host ?? "").isEmpty)
        }
    }

    @Test
    func allPresets_includesRequiredMainstreamProviders() {
        let names = Set(CloudModelProviderPreset.all.map(\.name))
        let requiredNames = [
            "OpenAI",
            "Anthropic",
            "Google Gemini",
            "xAI",
            "DeepSeek",
            "Kimi",
            "MiniMax",
            "GLM",
            "Qwen",
            "Mistral AI",
            "Cohere",
            "Perplexity",
            "OpenRouter",
            "Vercel AI Gateway",
            "Fireworks AI",
            "Together AI",
            "Groq",
            "Cerebras",
            "DeepInfra",
            "SiliconFlow",
        ]
        for requiredName in requiredNames {
            #expect(names.contains(requiredName), "Missing required preset: \(requiredName)")
        }
    }

    @Test
    func allPresets_matchInferredResponseFormatAndBuildValidCloudModels() {
        for preset in CloudModelProviderPreset.all {
            let inferred = CloudModel.ResponseFormat.inferredFormat(fromEndpoint: preset.endpoint)
            #expect(inferred == preset.responseFormat, "Endpoint format mismatch for \(preset.name)")
            #expect(preset.modelListEndpoint == preset.responseFormat.defaultModelListEndpoint)

            let model = preset.makeCloudModel(deviceId: "unit-test-device")
            #expect(model.deviceId == "unit-test-device")
            #expect(model.endpoint == preset.endpoint)
            #expect(model.response_format == preset.responseFormat)
            #expect(model.model_list_endpoint == preset.modelListEndpoint)
            #expect(model.token.isEmpty)
            #expect(model.model_identifier.isEmpty)
        }
    }

    @Test
    func allPresets_andAddModelMenu_followCopyRules() throws {
        let forbiddenCredentialPhrase = ["api", "key"].joined(separator: " ")
        let forbiddenChinesePhrase = ["api", "密钥"].joined(separator: " ")

        for preset in CloudModelProviderPreset.all {
            for field in [preset.id, preset.name, preset.endpoint, preset.modelListEndpoint] {
                let lowered = field.lowercased()
                #expect(!lowered.contains(forbiddenCredentialPhrase))
                #expect(!lowered.contains(forbiddenChinesePhrase))
                #expect(!field.contains("·"))
                #expect(!field.contains("•"))
            }
        }

        let controller = SettingController.SettingContent.ModelController()
        let addMenuItems = controller.createAddModelMenuItems()
        let cloudMenu = try #require(addMenuItems.first as? UIMenu)
        #expect(cloudMenu.options.contains(.displayInline))
        #expect(cloudMenu.children.count == 2)

        let emptyModelAction = try #require(cloudMenu.children.first as? UIAction)
        #expect(emptyModelAction.title == String(localized: "Empty Model"))
        #expect(emptyModelAction.image == UIImage(systemName: "square.dashed"))

        let externalProviderMenu = try #require(cloudMenu.children.last as? UIMenu)
        #expect(externalProviderMenu.title == String(localized: "External Provider"))
        #expect(externalProviderMenu.image == UIImage(systemName: "cloud"))
        #expect(!externalProviderMenu.options.contains(.displayInline))

        let providerActions = try externalProviderMenu.children.map { try #require($0 as? UIAction) }
        #expect(providerActions.count == 20)
        #expect(providerActions.map(\.title) == CloudModelProviderPreset.all.map(\.name))

        for action in providerActions {
            #expect(action.image == nil, "Expected nil image for external provider action \(action.title)")
        }

        let menuTitles = [emptyModelAction.title, externalProviderMenu.title] + providerActions.map(\.title)
        for title in menuTitles {
            let lowered = title.lowercased()
            #expect(!lowered.contains(forbiddenCredentialPhrase))
            #expect(!lowered.contains(forbiddenChinesePhrase))
            #expect(!title.contains("·"))
            #expect(!title.contains("•"))
        }
    }

    @Test
    func cloudModelEditorController_initializesAndUsesNonCircleActionsIcon() {
        let controller = CloudModelEditorController(
            identifier: "preset-test-model",
            presentAuthorizationOnAppear: true,
        )
        controller.loadViewIfNeeded()

        #expect(controller.tokenInfoView != nil)
        #expect(controller.actionsBarItem.image == UIImage(systemName: "ellipsis"))
        #expect(controller.actionsBarItem.image != UIImage(systemName: "ellipsis.circle"))
    }

    @Test
    func modelController_filterBarItemUsesPlainIconAndTintInsteadOfCircle() {
        let controller = SettingController.SettingContent.ModelController()
        let originalShowCloud = controller.showCloudModels
        let originalShowLocal = controller.showLocalModels
        defer {
            controller.showCloudModels = originalShowCloud
            controller.showLocalModels = originalShowLocal
        }

        controller.showCloudModels = true
        controller.showLocalModels = true
        controller.updateFilterIcon()

        #expect(controller.filterBarItem.image == UIImage(systemName: "line.3.horizontal.decrease"))
        #expect(controller.filterBarItem.image != UIImage(systemName: "line.3.horizontal.decrease.circle"))
        #expect(controller.filterBarItem.tintColor == nil)

        controller.showCloudModels = false
        controller.updateFilterIcon()

        #expect(controller.filterBarItem.image == UIImage(systemName: "line.3.horizontal.decrease"))
        #expect(controller.filterBarItem.image != UIImage(systemName: "line.3.horizontal.decrease.circle.fill"))
        #expect(controller.filterBarItem.tintColor == .accent)
    }

    @Test
    func evaluationStatusController_filterBarItemUsesPlainIconAndTintInsteadOfCircle() {
        let emptyManifest = EvaluationManifest(title: "Test", description: "", suites: [])
        let options = EvaluationOptions(modelIdentifier: "test-model", manifesets: [emptyManifest])
        let session = EvaluationSession(options: options)
        let controller = EvaluationStatusController(session: session)

        controller.setupNavigation()
        #expect(controller.filterBarItem.image == UIImage(systemName: "line.3.horizontal.decrease"))
        #expect(controller.filterBarItem.image != UIImage(systemName: "line.3.horizontal.decrease.circle"))
        #expect(controller.filterBarItem.tintColor == nil)

        controller.applyOutcomeFilter(.pass)
        #expect(controller.filterBarItem.image == UIImage(systemName: "line.3.horizontal.decrease"))
        #expect(controller.filterBarItem.image != UIImage(systemName: "line.3.horizontal.decrease.circle.fill"))
        #expect(controller.filterBarItem.tintColor == .accent)

        controller.applyOutcomeFilter(nil)
        #expect(controller.filterBarItem.image == UIImage(systemName: "line.3.horizontal.decrease"))
        #expect(controller.filterBarItem.tintColor == nil)
    }
}
