//
//  SettingsChatTemplatePlacementTests.swift
//  FlowDownUnitTests
//

@testable import FlowDown
import Testing
import UIKit

@MainActor
struct SettingsChatTemplatePlacementTests {
    typealias GeneralController = SettingController.SettingContent.GeneralController
    typealias InferenceController = SettingController.SettingContent.InferenceController

    private func orderedTexts(in root: UIView) -> [String] {
        var result: [String] = []
        if let label = root as? UILabel, let text = label.text, !text.isEmpty {
            result.append(text)
        }
        for subview in root.subviews {
            result.append(contentsOf: orderedTexts(in: subview))
        }
        return result
    }

    @Test
    func generalSettings_placesChatTemplateInsideChatSection() throws {
        let controller = GeneralController()
        controller.loadViewIfNeeded()

        let texts = orderedTexts(in: controller.stackView)
        let chatIndex = try #require(texts.firstIndex(of: String(localized: "Chat")))
        let templateIndex = try #require(texts.firstIndex(of: String(localized: "Chat Template")))
        let editorIndex = try #require(texts.firstIndex(of: String(localized: "Editor")))

        #expect(chatIndex < templateIndex)
        #expect(templateIndex < editorIndex)
    }

    @Test
    func inferenceSettings_removesConversationSectionAndChatTemplate() {
        let controller = InferenceController()
        controller.loadViewIfNeeded()

        let texts = orderedTexts(in: controller.stackView)
        #expect(!texts.contains(String(localized: "Chat Template")))
        #expect(!texts.contains(String(localized: "Conversation")))
        #expect(texts.contains(String(localized: "Parameters")))
    }
}
