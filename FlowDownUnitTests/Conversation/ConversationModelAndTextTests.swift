@testable import ChatClientKit
@preconcurrency @testable import FlowDown
import Foundation
import Storage
import Testing

@Suite(.serialized, .globalAppState)
struct ConversationModelAndTextTests {
    @Test @MainActor
    func `old conversation resolves to the global default without writing modelId`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        let storedModel = "old-conversation-model-\(UUID().uuidString)"
        let conversation = FlowDownTestContext.makeConversation(title: "Global Model Tests \(UUID().uuidString.prefix(8))") {
            $0.update(\.modelId, to: storedModel)
        }
        defer { ConversationManager.shared.deleteConversation(identifier: conversation.id) }
        let before = try #require(ConversationManager.shared.conversation(identifier: conversation.id))
        let session = ConversationSessionManager.shared.session(for: conversation.id)
        await session.waitUntilOpen()
        session.models.chat = storedModel
        session.updateModels()
        #expect(session.models.chat == ModelManager.ModelIdentifier.defaultModelForConversation)
        let after = try #require(ConversationManager.shared.conversation(identifier: conversation.id))
        #expect(after.modelId == storedModel && after.modified == before.modified)
    }

    @Test
    func `tool registry, auxiliary model, rewrite actions, metadata normalization, and visual predicates`() {
        let names = ModelToolsManager.shared.tools.map { $0.functionName }
        #expect(!names.contains("web_search") && names.contains("scrape_web_page"))

        let models = ConversationSession.Models()
        #expect(models.auxiliary == nil)
        models.chat = "chat-model-a"
        #expect(models.auxiliary == "chat-model-a")
        models.chat = "chat-model-b"
        #expect(models.auxiliary == "chat-model-b")

        #expect(RewriteAction.allCases.count == 6)
        for action in RewriteAction.allCases { #expect(!action.title.isEmpty && !action.prompt.isEmpty && action.icon != nil) }
        #expect(ConversationMetadataToolCall.normalizedTitle("**1234567890123456789012345678901234567890**") == "12345678901234567890123456789012")
        #expect(ConversationMetadataToolCall.normalizedIcon("Status ✅ complete") == "✅")

        let image = ConvTest.imageAttachment()
        let describedImage = ConvTest.imageAttachment(text: "A red square")
        let text = ConvTest.textAttachment()
        #expect(ConversationSession.hasImagesRequiringVisualInput([image], modelCapabilities: []))
        #expect(ConversationSession.hasImagesRequiringVisualInput([text, image], modelCapabilities: [.tool]))
        #expect(!ConversationSession.hasImagesRequiringVisualInput([image], modelCapabilities: [.visual]))
        #expect(!ConversationSession.hasImagesRequiringVisualInput([describedImage], modelCapabilities: []))
        #expect(!ConversationSession.hasImagesRequiringVisualInput([text], modelCapabilities: []))
    }

    @Test @MainActor
    func `stored web search replay, retired auxiliary default, and visual input handling`() async throws {
        try await ConvTest.withSession { _, session in
            ConvTest.append(session, .user, "Question")
            let row = ConvTest.append(session, .webSearch)
            session.encodeToolRequestAndAttachToToolMessage(ToolRequest(id: "old-search", name: "web_search", args: ""), message: row)
            let replayed = await ConvTest.replay(session)
            let calls = replayed.compactMap { message -> [ChatRequestBody.Message.ToolCall]? in
                if case let .assistant(_, toolCalls, _) = message { return toolCalls }
                return nil
            }.flatMap(\.self)
            let call = try #require(calls.first { $0.id == "old-search" })
            #expect(call.function.name == "web_search" && call.function.arguments == "{}")
            #expect(replayed.contains {
                if case let .tool(_, toolCallID) = $0 { return toolCallID == "old-search" }
                return false
            })
        }

        let retiredKey = "Model.Default.Auxiliary"
        let previous = UserDefaults.standard.object(forKey: retiredKey)
        defer { UserDefaults.standard.set(previous, forKey: retiredKey) }
        UserDefaults.standard.set(Data(#""retired-task-model""#.utf8), forKey: retiredKey)
        try await ConvTest.withSession(modelID: "conversation-model") { _, session in
            session.updateModels()
            let globalDefault = ModelManager.ModelIdentifier.defaultModelForConversation
            #expect(session.models.chat == globalDefault && session.models.auxiliary == globalDefault)
        }

        try await ConvTest.withSession { _, session in
            let messages = await session.makeMessageFromAttachments([ConvTest.imageAttachment()], modelCapabilities: [.visual])
            guard messages.count == 1, case let .user(.parts(parts), _) = messages.first else {
                Issue.record("Expected a user message with content parts.")
                return
            }
            let imageURLs = parts.compactMap { part -> URL? in
                if case let .imageURL(url, _) = part { url } else { nil }
            }
            #expect(imageURLs.count == 1 && imageURLs.first?.absoluteString.hasPrefix("data:image/png;base64,") == true)
            await session.noteImagesRequiringVisualInput([ConvTest.imageAttachment()], modelCapabilities: [.visual])
            #expect(!session.messages.contains { $0.role == .hint })
        }

        try await ConvTest.withSession { _, session in
            let attachments = [ConvTest.imageAttachment()]
            #expect(await session.makeMessageFromAttachments(attachments, modelCapabilities: []).isEmpty)
            await session.noteImagesRequiringVisualInput(attachments, modelCapabilities: [])
            let hints = session.messages.filter { $0.role == .hint }
            #expect(hints.count == 1 && hints.first?.document == ConversationSession.visualInputUnsupportedHintText)
            #expect(!session.messages.contains { $0.role == .assistant })
        }
    }

    @Test(arguments: [
        ("fireworks/models/deepseek-v4p1-flash-1017", "deepseek-v4p1-flash-1017"), ("plain-model", "plain-model"),
        ("vendor/ spaced-model ", "spaced-model"), ("vendor/model/", "vendor/model/"),
    ]) @MainActor
    func `model button shows the last path component`(name: String, expected: String) {
        #expect(ChatView.modelButtonTitle(for: name) == expected)
    }

    @Test(arguments: [("No images.", "Switch models.", "No images. Switch models."), ("不支持图像输入。", "请切换模型。", "不支持图像输入。请切换模型。")])
    func `hint sentences are spaced for Latin text and not after full-width punctuation`(a: String, b: String, expected: String) {
        #expect(ConversationSession.joinedSentences(a, b) == expected)
    }

    @Test(arguments: [
        (#"{"title": "Kyoto trip plan", "icon": "⛩️"}"#, "Kyoto trip plan" as String?, "⛩️" as String?),
        (#"{"title": "Budget review notes"}"#, "Budget review notes", nil),
        ("not json", nil, nil),
        (#"{"title": "  ", "icon": ""}"#, nil, nil),
    ])
    func `conversation metadata tool call parses valid and rejects malformed arguments`(arguments: String, title: String?, icon: String?) {
        #expect(ConversationMetadataToolCall.parse(arguments: arguments) == title.map { ConversationMetadata(title: $0, icon: icon) })
    }

    @Test(arguments: [
        ("今天是 2026 年 11 月 12 日，星期四[^Date_001]。", "今天是 2026 年 11 月 12 日，星期四。"),
        ("Today is Thursday [^Date_001].", "Today is Thursday."),
        ("Today is Thursday [^Date_001]", "Today is Thursday"),
        ("Today [^Date_001] is Thursday.", "Today is Thursday."),
        ("Today [^Date_001]is Thursday.", "Today is Thursday."),
        ("Today[^Date_001] is Thursday.", "Today is Thursday."),
        ("The sky is blue[^7].", "The sky is blue."),
        ("The sky is blue[^7, 8].", "The sky is blue."),
        ("今天是星期四[^Date_001]，天气晴[^Weather_1]。\n\nIt is sunny [^Weather_002] [^3]. Enjoy[^Source1]!", "今天是星期四，天气晴。\n\nIt is sunny. Enjoy!"),
        ("Today[^Date_001]: Thursday.", "Today: Thursday."),
        ("The sky is blue[^1](https://x).", "The sky is blue[^1](https://x)."),
        ("Write `[^Date_001]` to cite, or ``a ` [^7]``.", "Write `[^Date_001]` to cite, or ``a ` [^7]``."),
        ("Use `date` here[^Date_001] and `time` there.", "Use `date` here and `time` there."),
        ("Example:\n\n```markdown\nA fact[^Date_001].\nAnother[^7]\n```\n\nDone.", "Example:\n\n```markdown\nA fact[^Date_001].\nAnother[^7]\n```\n\nDone."),
        ("- Example:\n\n  ```markdown\n  A fact[^Date_001].\n  ```\n\n- Done[^Date_002].", "- Example:\n\n  ```markdown\n  A fact[^Date_001].\n  ```\n\n- Done."),
        ("The sky is blue[^note].\n\n[^note]: Rayleigh scattering explains it.", "The sky is blue[^note].\n\n[^note]: Rayleigh scattering explains it."),
        ("The sky is blue[^1] and wide[^2].\n\n[^1]: Rayleigh scattering.\n   [^2]: Look up.", "The sky is blue[^1] and wide[^2].\n\n[^1]: Rayleigh scattering.\n   [^2]: Look up."),
        ("The sky is blue[^note], today[^Date_001].\n\n[^note]: Rayleigh scattering.", "The sky is blue[^note], today.\n\n[^note]: Rayleigh scattering."),
        ("今天是星期四[^来源1]。", "今天是星期四。"),
        ("Today is Thursday [^doc1].", "Today is Thursday."),
        ("The angle is \\( x[^k1] + y[^2] \\) and the cost is $a[^2]$ here.", "The angle is \\( x[^k1] + y[^2] \\) and the cost is $a[^2]$ here."),
        ("Therefore:\n\n$$\nx[^2] + y[^k1]\n$$\n\nDone.", "Therefore:\n\n$$\nx[^2] + y[^k1]\n$$\n\nDone."),
        ("Therefore:\n\n\\[\nx[^2] + y[^k1]\n\\]\n\nDone.", "Therefore:\n\n\\[\nx[^2] + y[^k1]\n\\]\n\nDone."),
        ("We have \\( x^2 \\) here[^Date_001] and $y$ there [^7].", "We have \\( x^2 \\) here and $y$ there."),
        ("It costs $5 today[^Date_001] and $6 tomorrow.", "It costs $5 today and $6 tomorrow."),
        ("  First  line[^Date_001] .\n\n\tSecond line  \n", "  First  line .\n\n\tSecond line  \n"),
        ("", ""),
    ])
    func `reference resolution without links strips invented markers and keeps protected syntax`(input: String, expected: String) {
        #expect(ConversationSession.resolveReferences(in: input, with: [:]) == expected)
    }

    @Test(arguments: [
        ("The sky is blue[^7].", [1: "https://example.com/1"], "The sky is blue."),
        ("The sky is blue[^1].", [1: "https://example.com/1"], "The sky is blue[^1](https://example.com/1)."),
        ("The sky is blue[^1, 2].", [1: "https://example.com/1"], "The sky is blue[^1](https://example.com/1)."),
        ("The sky is blue[^1, ^2].", [1: "https://example.com/1"], "The sky is blue[^1](https://example.com/1)."),
        ("Blue sky[^1, 2]. Today is Thursday [^Date_001]. Nothing here[^9].", [1: "https://example.com/1", 2: "https://example.com/2"], "Blue sky[^1](https://example.com/1) [^2](https://example.com/2). Today is Thursday. Nothing here."),
        ("The sky is blue[^1](https://x).", [1: "https://example.com/1"], "The sky is blue[^1](https://x)."),
        ("", [1: "https://example.com/1"], ""),
    ])
    func `reference resolution with links rewrites mapped citations`(input: String, links: [Int: String], expected: String) {
        #expect(ConversationSession.resolveReferences(in: input, with: links) == expected)
    }

    @Test(arguments: [
        "Use [^a-z] to match anything but lowercase letters.",
        "Then [^0-9] skips the digits.",
        "A quoted string is \"[^\"]*\" in most engines.",
        "Split the path with [^/]+ and join it again.",
        "Also [^a-z0-9_.-], [^\\s], [^ ], [^Source 1] and [^a b] stay.",
        "Anything but [^abc] works, and x[^n] is the n-th power.",
        "Words such as [^note], [^Weather], [^x], [^来源] and [^Date_] stay too.",
        "  Leading spaces, tabs\t and  double  spaces .\r\n\n- [ ] task\n- [link](https://example.com) ^caret [brackets]\n\n",
    ])
    func `character classes and plain prose stay unchanged byte for byte`(reply: String) {
        #expect(Array(ConversationSession.resolveReferences(in: reply, with: [:]).utf8) == Array(reply.utf8))
        #expect(Array(ConversationSession.resolveReferences(in: reply, with: [1: "https://example.com/1"]).utf8) == Array(reply.utf8))
    }

    @Test @MainActor
    func `search handles longer lowercase forms, sidebar recent ordering, deterministic search ranking, and preview collapsing`() async throws {
        try await ConvTest.withSession(scanAll: true) { conversation, session in
            ConvTest.append(session, .user, "İstanbul'a gidiyorum")
            session.save()
            for query in ["gidiyorum", "GIDIYORUM"] {
                let results = ConversationManager.shared.searchConversations(query: query).filter { $0.conversation.id == conversation.id }
                #expect(results.count == 1 && results.first?.matchType == .message && results.first?.messagePreview?.contains("gidiyorum") == true)
            }
        }

        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let olderFav = conv("conv-fav-old", "Pinned Older", base.addingTimeInterval(-3600), favorite: true)
        let newerFav = conv("conv-fav-new", "Pinned Newer", base.addingTimeInterval(-600), favorite: true)
        let newest = conv("conv-reg-new", "Newest Chat", base)
        let tieA = conv("conv-tie-a", "Tie A", base.addingTimeInterval(-1200))
        let tieB = conv("conv-tie-b", "Tie B", base.addingTimeInterval(-1200))
        let empty = conv("conv-empty", "Empty Chat", base.addingTimeInterval(-7200))
        let recentMsgs: [Conversation.ID: [Message]] = [
            newest.id: [
                msg(newest.id, .system, "Hidden system prompt"), msg(newest.id, .user, "First line"),
                msg(newest.id, .assistant, "Line one\n\nLine two\t  Line three"), msg(newest.id, .system, "Trailing system note"),
            ],
            empty.id: [msg(empty.id, .system, "Only system message")],
        ]
        let recent = ConversationManager.buildRecentResults(conversations: [empty, tieB, olderFav, newest, tieA, newerFav], messagesProvider: { recentMsgs[$0] ?? [] })
        #expect(recent.map(\.conversation.id) == [newerFav.id, olderFav.id, newest.id, tieA.id, tieB.id, empty.id])
        #expect(recent.allSatisfy { $0.matchType == .recent })
        #expect(recent.first { $0.conversation.id == newest.id }?.messagePreview == "Line one Line two Line three")
        #expect(recent.first { $0.conversation.id == empty.id }?.messagePreview == nil)

        let titleOlder = conv("title-old", "Spotlight Roadmap", base.addingTimeInterval(-3600))
        let titleNewer = conv("title-new", "Spotlight Shortcuts", base.addingTimeInterval(-600))
        let titleTieA = conv("title-tie-a", "Spotlight Alpha", base.addingTimeInterval(-1800))
        let titleTieB = conv("title-tie-b", "Spotlight Beta", base.addingTimeInterval(-1800))
        let msgNewest = conv("msg-newest", "General Notes", base)
        let msgOlder = conv("msg-older", "Architecture", base.addingTimeInterval(-7200))
        let unrelated = conv("unrelated", "Groceries", base.addingTimeInterval(600))
        let searchMsgs: [Conversation.ID: [Message]] = [
            titleNewer.id: [msg(titleNewer.id, .assistant, "Latest\npreview for title match")],
            msgNewest.id: [msg(msgNewest.id, .user, "Mentioning spotlight\nin a message body")],
            msgOlder.id: [msg(msgOlder.id, .assistant, "Earlier spotlight reference here")],
            unrelated.id: [msg(unrelated.id, .system, "spotlight inside system prompt should not match")],
        ]
        let search = ConversationManager.buildSearchResults(
            query: "spotlight",
            conversations: [msgOlder, unrelated, titleTieB, titleOlder, msgNewest, titleTieA, titleNewer],
            messagesProvider: { searchMsgs[$0] ?? [] }
        )
        #expect(search.map(\.conversation.id) == [titleNewer.id, titleTieA.id, titleTieB.id, titleOlder.id, msgNewest.id, msgOlder.id])
        #expect(search.map(\.matchType) == [.title, .title, .title, .title, .message, .message])
        #expect(search[0].messagePreview == "Latest preview for title match" && search[4].messagePreview?.contains("Mentioning spotlight in a message body") == true)

        for blank in ["", "   \n "] {
            #expect(ConversationManager.buildSearchResults(query: blank, conversations: [conv("c1", "Hello", Date())], messagesProvider: { _ in [] }).isEmpty)
        }
        #expect(ConversationManager.collapsedSingleLinePreview(from: "  Hello\n\nWorld\t!  ") == "Hello World !")
        #expect(ConversationManager.collapsedSingleLinePreview(from: "   \n\t  ") == nil && ConversationManager.collapsedSingleLinePreview(from: "") == nil)
    }

    private func conv(_ id: String, _ title: String, _ creation: Date, favorite: Bool = false) -> Conversation {
        let c = Conversation(deviceId: Storage.deviceId)
        c.update(\.objectId, to: id)
        c.update(\.title, to: title)
        c.update(\.creation, to: creation)
        c.update(\.isFavorite, to: favorite)
        return c
    }

    private func msg(_ conversationID: Conversation.ID, _ role: Message.Role, _ text: String) -> Message {
        let m = Message(deviceId: Storage.deviceId)
        m.update(\.conversationId, to: conversationID)
        m.update(\.role, to: role)
        m.update(\.document, to: text)
        return m
    }
}
