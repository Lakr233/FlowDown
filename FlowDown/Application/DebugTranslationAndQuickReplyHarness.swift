//
//  DebugTranslationAndQuickReplyHarness.swift
//  FlowDown
//

#if DEBUG
    import ChatClientKit
    import Foundation
    @preconcurrency import Storage
    import SwiftUI
    import UIKit

    @MainActor
    enum DebugTranslationAndQuickReplyHarness {
        static let translationScenarioKey = "FLOWDOWN_TRANSLATION_HARNESS"
        static let quickReplyHarnessKey = "FLOWDOWN_QUICK_REPLY_HARNESS"

        static var isActive: Bool {
            translationScenario != nil || isQuickReplyHarnessEnabled
        }

        static var translationScenario: String? {
            let raw = ProcessInfo.processInfo.environment[translationScenarioKey]?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return (raw?.isEmpty == false) ? raw : nil
        }

        static var isQuickReplyHarnessEnabled: Bool {
            ProcessInfo.processInfo.environment[quickReplyHarnessKey] == "1"
        }

        private static var hasInstalled = false

        static func runIfNeeded(in controller: MainController) {
            guard isActive, !hasInstalled else { return }
            hasInstalled = true

            if isQuickReplyHarnessEnabled {
                seedQuickReplyConversationsAndOpenSidebar(in: controller)
            }

            if let scenario = translationScenario {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak controller] in
                    guard let controller else { return }
                    if scenario == "settings_general" {
                        presentGeneralSettings(from: controller)
                    } else {
                        presentTranslationSheet(scenario: scenario, from: controller)
                    }
                }
            }
        }

        private static func presentGeneralSettings(from controller: UIViewController) {
            #if !targetEnvironment(macCatalyst)
                let settings = SettingController()
                let general = SettingController.SettingContent.GeneralController()
                settings.pushViewController(general, animated: false)
                controller.present(settings, animated: true) {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                        let scrollView = general.scrollView
                        let maxOffsetY = max(
                            -scrollView.adjustedContentInset.top,
                            scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom,
                        )
                        scrollView.setContentOffset(CGPoint(x: 0, y: maxOffsetY), animated: false)
                    }
                }
            #endif
        }

        private static func seedQuickReplyConversationsAndOpenSidebar(in controller: MainController) {
            let now = Date()
            let earlier = now.addingTimeInterval(-420)
            let earliest = now.addingTimeInterval(-1200)

            _ = InferenceIntentHandler.persistQuickReplyConversation(
                modelIdentifier: "",
                userMessage: "",
                attachments: [],
                response: "已收到通过快捷指令发送的附件。",
                reasoning: "",
                date: earliest,
                titleSource: nil,
            )

            _ = InferenceIntentHandler.persistQuickReplyConversation(
                modelIdentifier: "",
                userMessage: "请帮我总结这篇关于端侧与私有云计算协同架构的技术白皮书，重点提炼隐私边界、延迟表现以及工具调用协议的核心差异，并给出三条可落地的工程建议。",
                attachments: [],
                response: "以下是白皮书核心要点与三条工程建议。",
                reasoning: "",
                date: earlier,
                titleSource: "请帮我总结这篇关于端侧与私有云计算协同架构的技术白皮书，\n重点提炼隐私边界、延迟表现以及工具调用协议的核心差异，并给出三条可落地的工程建议。",
            )

            _ = InferenceIntentHandler.persistQuickReplyConversation(
                modelIdentifier: "",
                userMessage: "帮我把这段更新日志润色得更简洁自然",
                attachments: [],
                response: "已为你精简更新日志，保留了全部关键改动。",
                reasoning: "",
                date: now,
                titleSource: "帮我把这段更新日志润色得更简洁自然",
            )

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak controller] in
                guard let controller else { return }
                controller.isSidebarCollapsed = false
                controller.view.setNeedsUpdateConstraints()
                controller.view.layoutIfNeeded()
            }
        }

        private static func presentTranslationSheet(scenario: String, from controller: UIViewController) {
            let suiteName = "wiki.qaq.fd.debug.translation.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suiteName) ?? .standard
            defaults.removePersistentDomain(forName: suiteName)

            let cloudWithTools = makeSampleCloudModel(
                id: "debug-claude-sonnet",
                name: "Claude Sonnet 4.6",
                modelIdentifier: "claude-sonnet-4-6",
                capabilities: [.tool, .visual],
            )
            let cloudNoTools = makeSampleCloudModel(
                id: "debug-deepseek-plain",
                name: "DeepSeek V3",
                modelIdentifier: "deepseek-chat",
                capabilities: [],
            )

            let models: [TranslationModelOption]
            let inputText: String
            let chunks: [ChatResponseChunk]
            let structuredEnabled: Bool
            var chunkInterval: Duration = .milliseconds(80)

            switch scenario {
            case "pcc_streaming":
                models = [.privateCloudCompute, .cloud(cloudWithTools), .cloud(cloudNoTools)]
                defaults.set(PrivateCloudComputeIdentity.modelIdentifier, forKey: "wiki.qaq.fd.tp.selectedModelIdentifier")
                defaults.set("中文（普通话，简体）", forKey: "wiki.qaq.fd.tp.selectedLanguageHint")
                structuredEnabled = false
                chunkInterval = .milliseconds(110)
                inputText = """
                Private Cloud Compute streams translated Markdown smoothly while keeping footer menus responsive.
                """
                let tokens = [
                    "**Private Cloud Compute** ", "正在持续流式输出译文，", "与此同时底部的", "模型选择菜单与", "目标语言菜单",
                    "都应保持完全可点击、", "正常弹出，", "不会被刷新过程打断。\n\n",
                    "- 第一点：", "流式内容更新", "仅限于结果列表区域，", "不会触发底部按钮重绘。\n",
                    "- 第二点：", "使用 `ListViewKit` 与 ", "`MarkdownView` ", "平滑呈现增量文字。\n",
                    "- 第三点：", "随时可以切换模型、", "更改语言或重新翻译，", "交互始终顺畅稳定。\n\n",
                    "持续流式验证中：", "第一段，", "第二段，", "第三段，", "第四段，",
                    "第五段，", "第六段，", "第七段，", "第八段，", "第九段，",
                    "第十段，", "第十一段，", "第十二段，", "第十三段，", "第十四段，",
                    "第十五段，", "第十六段，", "第十七段，", "第十八段，", "第十九段，",
                    "第二十段，", "第二十一段，", "第二十二段，", "第二十三段，", "第二十四段，",
                    "第二十五段，", "第二十六段，", "第二十七段，", "第二十八段，", "第二十九段，",
                    "第三十段，", "流式传输验证完成。",
                ]
                chunks = tokens.map { .text($0) }

            case "pcc_plain":
                models = [.privateCloudCompute]
                defaults.set(PrivateCloudComputeIdentity.modelIdentifier, forKey: "wiki.qaq.fd.tp.selectedModelIdentifier")
                defaults.set("中文（普通话，简体）", forKey: "wiki.qaq.fd.tp.selectedLanguageHint")
                structuredEnabled = false
                inputText = """
                **Private Cloud Compute** extends Apple Intelligence into the cloud with verifiable privacy guarantees.
                - Requests are never stored or accessible to Apple.
                - Enable `Structured Translation` in Settings for segment-by-segment comparison.
                """
                chunks = [
                    .text("**Private Cloud Compute** 将 Apple 智能扩展到云端，并提供可验证的隐私保障。\n\n"),
                    .text("- 请求内容不会被存储，Apple 也无法访问。\n"),
                    .text("- 如需逐段对照原文与译文，可在设置中开启 `结构化翻译`。"),
                ]

            case "pcc_structured":
                models = [.privateCloudCompute, .cloud(cloudWithTools), .cloud(cloudNoTools)]
                defaults.set(PrivateCloudComputeIdentity.modelIdentifier, forKey: "wiki.qaq.fd.tp.selectedModelIdentifier")
                defaults.set("中文（普通话，简体）", forKey: "wiki.qaq.fd.tp.selectedLanguageHint")
                structuredEnabled = true
                inputText = """
                **Private Cloud Compute** processes complex requests while preserving user privacy.
                Use `output_translation` to stream every translated segment reliably.
                - Works out of the box with zero API keys.
                """
                chunks = [
                    // Plain text chunk MUST be ignored in structured mode
                    .text("THIS PLAIN TEXT MUST NEVER APPEAR IN STRUCTURED MODE"),
                    .tool(makeToolRequest(
                        id: "seg-1",
                        segments: [
                            (
                                "**Private Cloud Compute** processes complex requests while preserving user privacy.",
                                "**Private Cloud Compute** 可在保护用户隐私的前提下处理复杂请求。",
                            ),
                        ],
                    )),
                    .tool(makeToolRequest(
                        id: "seg-2",
                        segments: [
                            (
                                "Use `output_translation` to stream every translated segment reliably.",
                                "使用 `output_translation` 稳定输出每一段结构化译文。",
                            ),
                            (
                                "- Works out of the box with zero API keys.",
                                "- 开箱即用，无需配置 API 密钥。",
                            ),
                        ],
                    )),
                ]

            case "cloud_no_tools":
                models = [.cloud(cloudNoTools), .privateCloudCompute]
                defaults.set(cloudNoTools.id, forKey: "wiki.qaq.fd.tp.selectedModelIdentifier")
                defaults.set("中文（普通话，简体）", forKey: "wiki.qaq.fd.tp.selectedLanguageHint")
                structuredEnabled = true
                inputText = """
                FlowDown translates selected text with your preferred model.
                Models without tool calling automatically fall back to clean translation output.
                """
                chunks = [
                    .text("浮望可以使用你偏好的模型翻译选中的文本。\n\n"),
                    .text("不支持工具调用的模型会自动以纯译文模式输出。"),
                ]

            default:
                return
            }

            let view = TranslationProviderView(
                initialInputText: inputText,
                availableModels: models,
                serviceFactory: { _ in
                    ScriptedTranslationChatService(chunks: chunks, chunkInterval: chunkInterval)
                },
                additionalPromptProvider: { "" },
                structuredTranslationProvider: { structuredEnabled },
                defaults: defaults,
                onFinish: { [weak controller] in
                    controller?.dismiss(animated: true)
                },
            )

            let host = UIHostingController(rootView: view)
            host.modalPresentationStyle = .pageSheet
            if let sheet = host.sheetPresentationController {
                sheet.detents = [
                    .custom(identifier: .init("translationSheet")) { context in
                        min(500, context.maximumDetentValue * 0.66)
                    },
                    .large(),
                ]
                sheet.prefersGrabberVisible = true
                sheet.preferredCornerRadius = 24
            }
            controller.present(host, animated: true)
        }

        private static func makeSampleCloudModel(
            id: String,
            name: String,
            modelIdentifier: String,
            capabilities: Set<ModelCapabilities>,
        ) -> CloudModel {
            CloudModel(
                deviceId: "debug-harness",
                objectId: id,
                model_identifier: modelIdentifier,
                endpoint: "https://api.example.com/v1/chat/completions",
                capabilities: capabilities,
                name: name,
            )
        }

        private static func makeToolRequest(
            id: String,
            segments: [(String, String)],
        ) -> ToolRequest {
            let payload: [String: Any] = [
                "segments": segments.map { ["input": $0.0, "translated": $0.1] },
            ]
            let data = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
            let args = String(decoding: data, as: UTF8.self)
            let wrapped: [String: String] = [
                "id": id,
                "name": TranslationProviderModel.outputTranslationToolName,
                "args": args,
            ]
            let wrappedData = try! JSONSerialization.data(withJSONObject: wrapped)
            return try! JSONDecoder().decode(ToolRequest.self, from: wrappedData)
        }
    }

    private final class ScriptedTranslationChatService: ChatService, @unchecked Sendable {
        let errorCollector = ErrorCollector.new()
        let chunks: [ChatResponseChunk]
        let chunkInterval: Duration

        init(chunks: [ChatResponseChunk], chunkInterval: Duration = .milliseconds(80)) {
            self.chunks = chunks
            self.chunkInterval = chunkInterval
        }

        func streamingChat(body _: ChatRequestBody) async throws -> AnyAsyncSequence<ChatResponseChunk> {
            let scriptedChunks = chunks
            let interval = chunkInterval
            return AnyAsyncSequence(AsyncThrowingStream { continuation in
                let task = Task {
                    for chunk in scriptedChunks {
                        try? await Task.sleep(for: interval)
                        if Task.isCancelled { break }
                        continuation.yield(chunk)
                    }
                    continuation.finish()
                }
                continuation.onTermination = { _ in task.cancel() }
            })
        }
    }
#endif
