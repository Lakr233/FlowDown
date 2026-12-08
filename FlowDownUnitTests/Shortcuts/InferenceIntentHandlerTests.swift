import AppIntents
import ChatClientKit
@testable import FlowDown
import Foundation
import Storage
import Testing
import UniformTypeIdentifiers

struct InferenceIntentHandlerTests {
    @Test
    func `execute uses injected dependencies to return streamed text`() async throws {
        var dependencies = InferenceIntentHandler.Dependencies.live
        dependencies.resolveModelIdentifier = { _ in "shortcut-model" }
        dependencies.modelCapabilities = { _ in [] }
        dependencies.preparePrompt = { "System Prompt" }
        dependencies.streamingInfer = { _, messages, tools, toolChoice in
            #expect(messages.count == 2)
            #expect(tools == nil)
            #expect(toolChoice == nil)
            return makeResponseStream([.text("shortcut response")])
        }
        dependencies.persistConversation = { _, _, _, _, _, _, _ in
            Issue.record("execute should not persist conversations in this test")
        }

        let response = try await InferenceIntentHandler.execute(
            model: nil,
            message: "Hello",
            image: nil,
            audio: nil,
            options: .init(allowsImages: false),
            dependencies: dependencies,
        )

        #expect(response == "shortcut response")
    }

    @Test
    func `execute falls back to tool call summary when model emits only tool requests`() async throws {
        let toolRequest = try JSONDecoder().decode(
            ToolRequest.self,
            from: Data(#"{"id":"tool-1","name":"web_scraper","args":"{}"}"#.utf8),
        )

        var dependencies = InferenceIntentHandler.Dependencies.live
        dependencies.resolveModelIdentifier = { _ in "shortcut-model" }
        dependencies.modelCapabilities = { _ in [] }
        dependencies.preparePrompt = { "" }
        dependencies.streamingInfer = { _, _, _, _ in
            makeResponseStream([.tool(toolRequest)])
        }

        let response = try await InferenceIntentHandler.execute(
            model: nil,
            message: "Hello",
            image: nil,
            audio: nil,
            options: .init(allowsImages: false),
            dependencies: dependencies,
        )

        #expect(!response.isEmpty)
        #expect(response.contains("1"))
    }

    @Test
    func `quickReplyTitle uses short input text directly`() {
        let title = InferenceIntentHandler.quickReplyTitle(
            from: "Summarize today's release notes",
            date: Date(timeIntervalSince1970: 1_700_000_000),
            locale: Locale(identifier: "en_US"),
        )
        #expect(title == "Summarize today's release notes")
    }

    @Test
    func `quickReplyTitle collapses multiline whitespace into a single line`() {
        let title = InferenceIntentHandler.quickReplyTitle(
            from: "  First line  \n\n\t Second line   Third  ",
            date: Date(timeIntervalSince1970: 1_700_000_000),
            locale: Locale(identifier: "en_US"),
        )
        #expect(title == "First line Second line Third")
    }

    @Test
    func `quickReplyTitle truncates inputs over 50 characters with ellipsis`() {
        let longInput = String(repeating: "a", count: 65)
        let title = InferenceIntentHandler.quickReplyTitle(
            from: longInput,
            date: Date(timeIntervalSince1970: 1_700_000_000),
            locale: Locale(identifier: "en_US"),
        )
        #expect(title.hasSuffix("…"))
        #expect(title.count == ConversationFallbackTitle.lengthLimit + 1)
    }

    @Test
    func `quickReplyTitle falls back to time-based Quick Reply title for empty or nil input`() {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let locale = Locale(identifier: "en_US")
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        let expected = String(format: String(localized: "Quick Reply %@"), formatter.string(from: date))

        #expect(InferenceIntentHandler.quickReplyTitle(from: nil, date: date, locale: locale) == expected)
        #expect(InferenceIntentHandler.quickReplyTitle(from: "   \n\t ", date: date, locale: locale) == expected)
    }

    @Test
    func `execute forwards custom title source instead of system prompt`() async throws {
        var capturedTitleSource: String? = "sentinel"
        var dependencies = InferenceIntentHandler.Dependencies.live
        dependencies.resolveModelIdentifier = { _ in "shortcut-model" }
        dependencies.modelCapabilities = { _ in [] }
        dependencies.preparePrompt = { "" }
        dependencies.streamingInfer = { _, _, _, _ in
            makeResponseStream([.text("Transcribed output")])
        }
        dependencies.persistConversation = { _, _, _, _, _, _, titleSource in
            capturedTitleSource = titleSource
        }

        _ = try await InferenceIntentHandler.execute(
            model: nil,
            message: "You are a transcription assistant. Return only the transcription.",
            image: nil,
            audio: nil,
            options: .init(
                allowsImages: false,
                saveToConversation: true,
                titleSource: .custom(nil),
            ),
            dependencies: dependencies,
        )

        #expect(capturedTitleSource == nil)
    }

    @Test
    func `transcribe audio title hint strips file extension and ignores blank names`() {
        guard #available(iOS 18.0, macCatalyst 18.0, *) else { return }

        let named = IntentFile(data: Data([0x01]), filename: "Standup Notes.m4a", type: .mpeg4Audio)
        #expect(TranscribeAudioIntent.conversationTitleHint(from: named) == "Standup Notes")

        let unnamed = IntentFile(data: Data([0x01]), filename: "   ", type: .wav)
        #expect(TranscribeAudioIntent.conversationTitleHint(from: unnamed) == nil)
    }

    @Test
    @MainActor
    func `persistQuickReplyConversation preserves wind icon disables auto rename and applies input prefix`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()

        let originalShowGuideMessage = ConversationManager.shouldShowGuideMessage
        ConversationManager.shouldShowGuideMessage = false
        defer { ConversationManager.shouldShowGuideMessage = originalShowGuideMessage }

        let expectedIconData = InferenceIntentHandler.quickReplyIconEmoji.textToImage(size: 128)?.pngData() ?? Data()
        let conversation = InferenceIntentHandler.persistQuickReplyConversation(
            modelIdentifier: "shortcut-model",
            userMessage: "Explain Swift concurrency\nin one sentence",
            attachments: [],
            response: "Structured concurrency scopes async tasks cleanly.",
            reasoning: "",
            date: Date(timeIntervalSince1970: 1_700_000_000),
            titleSource: "Explain Swift concurrency\nin one sentence",
        )
        defer {
            ConversationManager.shared.deleteConversation(identifier: conversation.id)
        }

        let stored = try #require(sdb.conversationWith(identifier: conversation.id))
        #expect(stored.title == "Explain Swift concurrency in one sentence")
        #expect(stored.shouldAutoRename == false)
        #expect(stored.icon == expectedIconData)
        #expect(!stored.icon.isEmpty)
    }
}
