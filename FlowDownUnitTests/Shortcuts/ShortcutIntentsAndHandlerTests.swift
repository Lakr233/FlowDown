import AppIntents
@testable import ChatClientKit
@testable import FlowDown
import Foundation
import Storage
import Testing
import UniformTypeIdentifiers

struct InferenceIntentHandlerTests {
    @Test
    func `execute streams text falls back to tool summary and forwards custom title source`() async throws {
        var deps = STTest.dependencies(appPrompt: "System Prompt", defaultModelID: "shortcut-model") { _, messages, tools, choice in
            #expect(messages.count == 2 && tools == nil && choice == nil)
            return makeResponseStream([.text("shortcut response")])
        }
        deps.persistConversation = { _, _, _, _, _, _, _ in Issue.record("execute should not persist conversations in this test") }
        #expect(try await STTest.execute(deps: deps) == "shortcut response")

        let toolDeps = STTest.dependencies(defaultModelID: "shortcut-model") { _, _, _, _ in
            makeResponseStream([.tool(ToolRequest(id: "tool-1", name: "web_scraper", args: "{}"))])
        }
        let toolSummary = try await STTest.execute(deps: toolDeps)
        #expect(!toolSummary.isEmpty && toolSummary.contains("1"))

        let titleRec = STTest.Recorder()
        let titleDeps = STTest.dependencies(defaultModelID: "shortcut-model", responseText: "Transcribed output", recorder: titleRec)
        _ = try await STTest.execute("You are a transcription assistant. Return only the transcription.", options: .init(allowsImages: false, saveToConversation: true, titleSource: .custom(nil)), deps: titleDeps)
        #expect(try #require(titleRec.persisted.first).titleSource == nil)
    }

    @Test(arguments: [
        ("Summarize today's release notes", "Summarize today's release notes"),
        ("  First line  \n\n\t Second line   Third  ", "First line Second line Third"),
    ])
    func `quickReplyTitle normalizes short and multiline inputs`(row: (input: String, expected: String)) {
        #expect(InferenceIntentHandler.quickReplyTitle(from: row.input, date: Date(timeIntervalSince1970: 1_700_000_000), locale: Locale(identifier: "en_US")) == row.expected)
    }

    @Test
    func `quickReplyTitle truncates long text falls back when blank and audio title strips extension`() {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let locale = Locale(identifier: "en_US")
        let truncated = InferenceIntentHandler.quickReplyTitle(from: String(repeating: "a", count: 65), date: date, locale: locale)
        #expect(truncated.hasSuffix("…") && truncated.count == ConversationFallbackTitle.lengthLimit + 1)

        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        let expected = String(format: String(localized: "Quick Reply %@"), formatter.string(from: date))
        #expect(InferenceIntentHandler.quickReplyTitle(from: nil, date: date, locale: locale) == expected)
        #expect(InferenceIntentHandler.quickReplyTitle(from: "   \n\t ", date: date, locale: locale) == expected)

        if #available(iOS 18.0, macCatalyst 18.0, *) {
            #expect(TranscribeAudioIntent.conversationTitleHint(from: IntentFile(data: Data([0x01]), filename: "Standup Notes.m4a", type: .mpeg4Audio)) == "Standup Notes")
            #expect(TranscribeAudioIntent.conversationTitleHint(from: IntentFile(data: Data([0x01]), filename: "   ", type: .wav)) == nil)
        }
    }

    @Test
    @MainActor
    func `persistQuickReplyConversation preserves wind icon disables auto rename and applies input prefix`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        try await STTest.withNoGuideMessage {
            let expectedIconData = InferenceIntentHandler.quickReplyIconEmoji.textToImage(size: 128)?.pngData() ?? Data()
            let conversation = await InferenceIntentHandler.persistQuickReplyConversation(
                modelIdentifier: "shortcut-model", userMessage: "Explain Swift concurrency\nin one sentence", attachments: [],
                response: "Structured concurrency scopes async tasks cleanly.", reasoning: "",
                date: Date(timeIntervalSince1970: 1_700_000_000), titleSource: "Explain Swift concurrency\nin one sentence",
            )
            defer { ConversationManager.shared.deleteConversation(identifier: conversation.id) }
            let stored = try #require(ConversationManager.shared.conversation(identifier: conversation.id))
            #expect(stored.title == "Explain Swift concurrency in one sentence" && stored.shouldAutoRename == false && stored.icon == expectedIconData && !stored.icon.isEmpty)
        }
    }
}

@Suite(.serialized)
struct ShortcutIntentSmokeTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    @Test
    @MainActor
    func `create new conversation and search conversations intents work end to end`() async throws {
        try await STTest.withNoGuideMessage {
            let entity = try #require(try await STTest.make(CreateNewConversationIntent()) { $0.switchToConversation = false }.perform().value)
            defer { ConversationManager.shared.deleteConversation(identifier: entity.id) }
            #expect(!entity.id.isEmpty && ConversationManager.shared.conversation(identifier: entity.id) != nil)
        }

        let unique = UUID().uuidString
        try await STTest.withConversation(title: "Shortcut Search \(unique)", messages: [(.user, "Need summary for \(unique)", ""), (.assistant, "Prepared summary for \(unique)", "")]) { _ in
            let values = (try await STTest.make(SearchConversationsIntent()) {
                $0.keyword = unique
                $0.resultLimit = 0
            }.perform().value) ?? []
            #expect(values.count == 1 && values[0].contains("Shortcut Search \(unique)") && values[0].contains("Need summary for \(unique)") && values[0].contains("Prepared summary for \(unique)"))
        }
    }

    @Test
    @MainActor
    func `generate summarize translate and transcribe intents forward options and isolate prompts`() async throws {
        let genRec = STTest.Recorder()
        try await STTest.withDependencies(STTest.dependencies(defaultModelID: "shortcut-default-model", responseText: "Generated reply", recorder: genRec)) {
            let value = try await STTest.make(GenerateResponseIntent()) {
                $0.model = .init(id: "shortcut-model", displayName: "Shortcut Model", source: .cloud)
                $0.message = "Hello FlowDown"
                $0.saveToConversation = true
            }.perform().value
            let persisted = genRec.persisted.first
            #expect(value == "Generated reply" && genRec.resolvedModel?.id == "shortcut-model" && STTest.userText(in: genRec.streamedMessages.first ?? []) == "Hello FlowDown")
            #expect(persisted?.modelIdentifier == "shortcut-model" && persisted?.userMessage == "Hello FlowDown" && persisted?.titleSource == "Hello FlowDown" && persisted?.attachments.count == 0 && persisted?.response == "Generated reply")
        }

        let sumRec = STTest.Recorder()
        try await STTest.withDependencies(STTest.dependencies(appPrompt: "SHOULD_NOT_LEAK_CHAT_PROMPT", responseText: "Short summary", recorder: sumRec)) {
            let value = try await STTest.make(SummarizeTextIntent()) { $0.text = "Long article body" }.perform().value
            let messages = sumRec.streamedMessages.first ?? []
            let system = STTest.systemText(in: messages)
            #expect(value == "Short summary" && STTest.userText(in: messages) == "Long article body" && system.contains("Summarize") && !system.contains("SHOULD_NOT_LEAK_CHAT_PROMPT") && sumRec.preparePromptCallCount == 0)
        }

        let transRec = STTest.Recorder()
        try await STTest.withDependencies(STTest.dependencies(appPrompt: "SHOULD_NOT_LEAK_CHAT_PROMPT", responseText: "Hallo Welt", recorder: transRec)) {
            let value = try await STTest.make(TranslateTextIntent()) {
                $0.text = "Hello world"
                $0.targetLanguage = .german
            }.perform().value
            let messages = transRec.streamedMessages.first ?? []
            let system = STTest.systemText(in: messages)
            #expect(value == "Hallo Welt" && STTest.userText(in: messages) == "Hello world" && system.contains("Deutsch") && !system.contains("SHOULD_NOT_LEAK_CHAT_PROMPT") && transRec.preparePromptCallCount == 0)
        }

        guard #available(iOS 18.0, macCatalyst 18.0, *) else { return }
        let audioRec = STTest.Recorder()
        try await STTest.withDependencies(STTest.dependencies(capabilities: [.auditory], appPrompt: "SHOULD_NOT_LEAK_CHAT_PROMPT", responseText: "Transcribed speech", recorder: audioRec)) {
            let value = try await STTest.make(TranscribeAudioIntent()) {
                $0.model = .init(id: "audio-model", displayName: "Audio Model", source: .cloud)
                $0.audio = IntentFile(data: STTest.wavData(), filename: "sample.wav", type: .wav)
                $0.languageHint = "Japanese"
                $0.saveToConversation = true
            }.perform().value
            let messages = audioRec.streamedMessages.first ?? []
            let system = STTest.systemText(in: messages)
            let hasAudio = STTest.userContentParts(in: messages)?.contains {
                if case .audioBase64 = $0 { return true }
                return false
            }
            let persisted = audioRec.persisted.first
            #expect(value == "Transcribed speech" && audioRec.resolvedModel?.id == "audio-model" && hasAudio == true)
            #expect(system.contains("Japanese") && !system.contains("SHOULD_NOT_LEAK_CHAT_PROMPT") && audioRec.preparePromptCallCount == 0)
            #expect(persisted?.modelIdentifier == "audio-model" && persisted?.titleSource == "sample" && persisted?.attachments.count == 1 && persisted?.response == "Transcribed speech")
        }
    }
}

@Suite(.serialized)
struct ShortcutsScopeTests {
    @Test
    @MainActor
    func `new conversation url latest transcript and error descriptions`() async throws {
        #expect(try ShortcutUtilities.newConversationURL(initialMessage: nil).absoluteString == "flowdown://new/%20")
        #expect(try ShortcutUtilities.newConversationURL(initialMessage: "Hello/World?").absoluteString == "flowdown://new/Hello%2FWorld%3F")

        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        let unique = UUID().uuidString
        try await STTest.withConversation(title: "Unit \(unique)", messages: [(.user, "Hello \(unique)", ""), (.assistant, "Reply \(unique)", "Because \(unique)")]) { _ in
            let transcript = try ShortcutUtilities.latestConversationTranscript()
            for token in ["# Unit \(unique)", "Hello \(unique)", "Reply \(unique)", "Because \(unique)"] { #expect(transcript.contains(token)) }
        }

        let shortcutErrors: [ShortcutError] = [
            .emptyMessage, .modelUnavailable, .emptyResponse, .imageNotAllowed, .imageNotSupportedByModel,
            .invalidImage, .audioNotAllowed, .audioNotSupportedByModel, .invalidAudio, .invalidCandidates,
            .toolCallNotSupportedByModel, .appNotReady, .templateUnavailable, .invalidFields, .invalidAttachment, .inferenceFailed("Custom failure"),
        ]
        let utilityErrors: [ShortcutUtilitiesError] = [.unableToCreateURL, .invalidMessageEncoding, .conversationNotFound, .conversationHasNoMessages, .conversationHasNoReplies]
        for error in shortcutErrors { #expect(!(error.errorDescription ?? "").isEmpty) }
        for error in utilityErrors { #expect(!(error.errorDescription ?? "").isEmpty) }
    }
}
