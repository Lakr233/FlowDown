import Combine
@preconcurrency @testable import FlowDown
import Foundation
import KWWKAI
import MarkdownView
@testable import Storage
import Testing
import UIKit

/// A usage limit and an ended sign-in show a notice with a button where every other error shows its text.
@Suite(.serialized, .globalAppState)
struct SubscriptionNoticeTests {
    typealias S = FDConvSessionTests
    typealias T = SubscriptionTest
    typealias Chat = SubscriptionRequestChatTests
    typealias Events = SubscriptionEvents
    typealias Failure = SubscriptionRequestFailure

    /// The ways a reply can meet one of the two.
    enum Way: CaseIterable {
        case limitBeforeTheReply, limitInTheReply
        /// OpenAI refuses the token, with the code or with a text only.
        case signInRefused, tokenRefused
        /// The renewal before the request ends the sign-in.
        case endedByTheRenewal
        /// It was over before.
        case knownBefore

        var error: SubscriptionError {
            switch self {
            case .limitBeforeTheReply, .limitInTheReply: .usageLimitReached(.chatGPT)
            default: .signInExpired(.chatGPT)
            }
        }

        var reason: SubscriptionNotice.Reason { error == .usageLimitReached(.chatGPT) ? .usageLimit : .signInExpired }

        var answers: [SubscriptionServer.Answer] {
            switch self {
            case .limitBeforeTheReply: [.status(429, Events.errorBody(code: Failure.usageLimitCode))]
            case .limitInTheReply: [.events(Events.failed(code: Failure.usageLimitCode, after: "Half an answer"))]
            case .signInRefused: Array(repeating: .status(401, Events.errorBody(code: Failure.signInExpiredCode)), count: 2)
            case .tokenRefused: Array(repeating: .status(401, #"{"detail":"Unauthorized"}"#), count: 2)
            case .endedByTheRenewal, .knownBefore: []
            }
        }

        var tokens: FakeSubscriptionTokens { FakeSubscriptionTokens(failures: self == .endedByTheRenewal ? [error] : []) }
        var problem: SubscriptionError? { self == .knownBefore ? error : nil }
    }

    @MainActor
    private static func errors(_ session: ConversationSession) -> [(notice: SubscriptionNotice?, text: String)] {
        session.listEntries().compactMap { if case let .error(_, message, text) = $0 { (message.notice, text) } else { nil } }
    }

    // MARK: Written and Read

    @Test(arguments: Way.allCases) @MainActor
    func `the notice shows at once and after a start, and the file has an ordinary error`(_ way: Way) async throws {
        try await Chat.run(tokens: way.tokens, server: SubscriptionServer(way.answers), problem: way.problem) { h in
            let start = Date()
            try await Chat.send("Hi.", in: h)
            @MainActor func expectNotice(_ when: Comment, sourceLocation: SourceLocation = #_sourceLocation) throws {
                let error = try #require(Self.errors(h.session).last, sourceLocation: sourceLocation)
                let notice = try #require(error.notice, when, sourceLocation: sourceLocation)
                #expect(notice.reason == way.reason && notice.provider == .chatGPT && notice.accountID == T.accountID, when, sourceLocation: sourceLocation)
                #expect(abs(notice.date.timeIntervalSince(start)) < 30, when, sourceLocation: sourceLocation)
                #expect(error.text == way.error.errorDescription, "what is copied and shared", sourceLocation: sourceLocation)
            }
            try expectNotice("at once")

            // What a FlowDown that knows no notice reads: the reply it would have written itself.
            let reply = try #require(S.replies(h.store.tree).last)
            let text = try #require(way.error.errorDescription)
            #expect(reply.stopReason == "error" && reply.errorMessage == text && reply.fd?.modelId == T.chat)
            #expect(reply.content == [.text(PITextContent(text: ReplyErrorDocument.document(for: text)))])
            #expect(reply.rawStopReason == (way.reason == .usageLimit ? Failure.usageLimitCode : Failure.signInExpiredCode))
            #expect(h.rows.last == "assistant " + ReplyErrorDocument.document(for: text))
            #expect(ConversationArchive.hiddenReplies.hidesAssistantReply(
                document: ReplyErrorDocument.document(for: text), reasoningContent: "", hasAttachments: false, showingReasoning: true,
            ))

            await h.reopen()
            try expectNotice("after a start")
        }
    }

    @Test @MainActor
    func `the notice stays above the next reply and has the menu of an error`() async throws {
        let way = Way.limitBeforeTheReply
        try await Chat.run(server: SubscriptionServer(way.answers + [.events(Events.text("One."))])) { h in
            try await Chat.send("Hi.", in: h)
            try await Chat.send("Again.", in: h)
            #expect(h.rows.suffix(2) == ["user Again.", "assistant One."])
            #expect(Self.errors(h.session).map(\.notice?.reason) == [.usageLimit])
            let list = MessageListView()
            list.session = h.session
            let entries = list.entries(from: h.session.messages, isExecuting: false)
            let failed = try #require(entries.first { $0.errorDescription != nil })
            #expect(MessageMenuExecutor.entryMessageID(failed) == h.session.messages.first { $0.role == .assistant }?.objectId)
        }
    }

    @Test(arguments: [SubscriptionError.signInRequired(.chatGPT), .notEligible(.chatGPT), .temporarilyUnavailable(.chatGPT)]) @MainActor
    func `every other error stays an ordinary one`(_ error: SubscriptionError) async throws {
        let isKnown = error == .signInRequired(.chatGPT)
        let answers: [SubscriptionServer.Answer] = switch error {
        case .notEligible: [.status(403, Events.errorBody(code: "subscription_sharing_user_not_eligible"))]
        case .temporarilyUnavailable: [.status(503, Events.errorBody(code: "subscription_sharing_usage_unavailable"))]
        default: []
        }
        try await Chat.run(server: SubscriptionServer(answers), problem: isKnown ? error : nil) { h in
            try await Chat.send("Hi.", in: h)
            #expect(S.replies(h.store.tree).last?.rawStopReason == nil)
            for _ in 1 ... 2 {
                let shown = try #require(Self.errors(h.session).last)
                #expect(shown.notice == nil && shown.text == error.errorDescription)
                await h.reopen()
            }
        }
    }

    @Test
    func `only the model of a subscription can have one`() {
        for code in [Failure.usageLimitCode, Failure.signInExpiredCode] {
            #expect(SubscriptionNotice(code: code, modelID: T.chat) != nil)
            for model in ["", UUID().uuidString, PrivateCloudComputeCenter.modelIdentifier] { #expect(SubscriptionNotice(code: code, modelID: model) == nil) }
        }
        for code in ["", "rate_limit_exceeded", "context_length_exceeded"] { #expect(SubscriptionNotice(code: code, modelID: T.chat) == nil) }
    }

    // MARK: Row

    @Test(arguments: [280, 390, 744] as [CGFloat], [14, 17, 53] as [CGFloat]) @MainActor
    func `nothing of the notice is cut, and title, text and button come one after the other`(width: CGFloat, fontSize: CGFloat) async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        let cases: [(SubscriptionError, String)] = [
            (.usageLimitReached(.chatGPT), T.chat),
            (.signInExpired(.chatGPT), T.chat),
            (.balanceOrLimitReached(.openRouter), SubscriptionModelID(accountID: "ACC-OR", modelIdentifier: "vendor/m").id),
            (.signInExpired(.openRouter), SubscriptionModelID(accountID: "ACC-OR", modelIdentifier: "vendor/m").id),
            (.usageLimitReached(.kimiCode), SubscriptionModelID(accountID: "ACC-KIMI", modelIdentifier: "k3.2-flash").id),
            (.signInExpired(.kimiCode), SubscriptionModelID(accountID: "ACC-KIMI", modelIdentifier: "k3.2-flash").id),
            (.usageLimitReached(.openCodeGo), SubscriptionModelID(accountID: "ACC-OC", modelIdentifier: "gpt-6-luna").id),
            (.subscriptionUnavailable(.openCodeGo), SubscriptionModelID(accountID: "ACC-OC", modelIdentifier: "gpt-6-luna").id),
            (.signInExpired(.openCodeGo), SubscriptionModelID(accountID: "ACC-OC", modelIdentifier: "gpt-6-luna").id),
        ]
        for (error, modelID) in cases {
            let code = try #require(Failure.code(of: error))
            let notice = try #require(SubscriptionNotice(code: code, modelID: modelID))
            #expect(!notice.title.contains("·") && !notice.title.contains("•"))
            #expect(!notice.message.contains("·") && !notice.message.contains("•"))
            #expect(!notice.action.title.contains("·") && !notice.action.title.contains("•"))
            var theme = MessageListView().theme
            theme.fonts.body = .systemFont(ofSize: fontSize)
            theme.fonts.footnote = .systemFont(ofSize: fontSize * 0.8)
            let row = SubscriptionNoticeView(frame: CGRect(x: 0, y: 0, width: width, height: 1000))
            row.theme = theme
            row.show(notice)
            row.layoutIfNeeded()
            let content = row.contentView
            let labels = content.subviews.compactMap { $0 as? UILabel }, button = try #require(content.subviews.compactMap { $0 as? BlockButton }.first)
            #expect(labels.map(\.text) == [notice.title, notice.message] && button.accessibilityLabel == notice.action.title)
            for label in labels {
                let needed = label.sizeThatFits(CGSize(width: label.bounds.width, height: .greatestFiniteMagnitude))
                #expect(label.bounds.height >= needed.height && label.frame.maxX <= content.bounds.width + 0.5, "\(label.text ?? "")")
            }
            #expect(button.frame.maxX <= content.bounds.width && button.accessibilityTraits.contains(.button))
            #expect(SubscriptionNoticeView.height(for: notice, theme: theme, width: content.bounds.width) == button.frame.maxY)
            #expect(button.isAccessibilityElement && content.subviews.filter { !($0 is UIImageView) } == labels + [button])
            #expect(labels[0].frame.maxY <= labels[1].frame.minY && labels[1].frame.maxY <= button.frame.minY)
        }
    }

    // MARK: Button

    @Test(.timeLimit(.minutes(1))) @MainActor
    func `token provider expired notice opens Update Token alert directly and skips alert once updated`() async throws {
        try await SyncedDevice.with("notice-token-update") { device in
            SyncSettings.setSyncEnabled(false)
            let erase = SubscriptionAccountStore.eraseCredentials
            let (defaults, suite) = try StorageUnitTestSupport.makeDefaults("NoticeTokenSignIns")
            let previousShared = SubscriptionAccountSource.shared
            var told: [String] = []
            Indicator.presentObserver = { title, _ in told.append(title) }
            defer {
                SubscriptionAccountSource.shared = previousShared
                SubscriptionAccountStore.eraseCredentials = erase
                Indicator.presentObserver = nil
                defaults.removePersistentDomain(forName: suite)
            }
            try await T.with(accounts: []) { manager in
                let server = OpenCodeGoSubscriptionTests.FakeOpenCodeServer()
                server.update {
                    $0.modelsPayload = ["data": [
                        ["id": "gpt-6-luna", "name": "GPT-6 Luna", "type": "chat", "recommended_api": "responses", "go": ["featured": true]],
                    ]]
                }
                let credentials = SubscriptionCredentialMemoryStore()
                let sessions = SubscriptionSessions(store: credentials, openCodeGoClient: server.client)
                let signIn = SubscriptionSignIn(sessions: sessions, presenter: ChatGPTTestBrowser { _ in }, notifications: NotificationCenter())
                let source = SubscriptionAccountSource(sessions: sessions, signIn: signIn, defaults: defaults)
                source.connect(to: manager)
                SubscriptionAccountSource.shared = source
                _ = try await device.launch()

                let connected = try await source.connectToken(to: .openCodeGo, token: "oc_sk_1")
                let modelID = SubscriptionModelID(accountID: connected.accountID, modelIdentifier: "gpt-6-luna").id
                let code = try #require(Failure.code(of: SubscriptionError.signInExpired(.openCodeGo)))

                try await withAsyncWindow { _, controller in
                    // Notice dated after last sign-in: opens secure "Update Token" UIAlertController directly.
                    let expired = try #require(SubscriptionNotice(code: code, modelID: modelID, date: Date()))
                    #expect(expired.action.title == String(localized: "Update Token"))
                    expired.act(from: controller)
                    try await ConvTest.waitUntil(timeout: .seconds(5)) { controller.presentedViewController is UIAlertController }
                    let alert = try #require(controller.presentedViewController as? UIAlertController)
                    #expect(alert.title == String(localized: "Update Token"))
                    #expect(alert.textFields?.first?.isSecureTextEntry == true)
                    #expect(alert.actions.map(\.title) == [String(localized: "Cancel"), String(localized: "Continue")])
                    alert.dismiss(animated: false)
                    try await ConvTest.waitUntil(timeout: .seconds(5)) { controller.presentedViewController == nil }

                    // After updating token, a notice from before the update shows "Signed In" instead of alerting.
                    let beforeUpdate = Date().addingTimeInterval(-10)
                    _ = try await source.connectToken(to: .openCodeGo, token: "oc_sk_2", accountID: connected.accountID)
                    let staleNotice = try #require(SubscriptionNotice(code: code, modelID: modelID, date: beforeUpdate))
                    staleNotice.act(from: controller)
                    #expect(told == [String(localized: "Signed In")])
                    #expect(controller.presentedViewController == nil)
                }
            }
        }
    }

    @Test(.timeLimit(.minutes(1))) @MainActor
    func `the button of an ended sign-in opens the page, and not again once somebody signed in`() async throws {
        try await SubscriptionAccountSourceTests.with("notice") { desk in
            let shared = SubscriptionAccountSource.shared
            SubscriptionAccountSource.shared = desk.source
            var told: [String] = []
            Indicator.presentObserver = { title, _ in told.append(title) }
            defer {
                SubscriptionAccountSource.shared = shared
                Indicator.presentObserver = nil
            }
            let id = try await desk.signIn().accountID
            func notice(_ date: Date) throws -> SubscriptionNotice {
                try #require(SubscriptionNotice(code: Failure.signInExpiredCode, modelID: SubscriptionAccountSourceTests.model(id), date: date))
            }
            try await withAsyncWindow { _, controller in
                // Refused since: to this device it still looks signed in.
                let refused = try notice(Date())
                refused.act(from: controller)
                await desk.expectSoon("told") { told == [String(localized: "Signed In")] }
                #expect(desk.browser.pages.count == 2 && desk.server.read { $0.authorizeQueries.last?["client_id"] } == "oaiapp_1")
                #expect(desk.source.accounts.value.map(\.id) == [id])

                refused.act(from: controller)
                #expect(told.count == 2)
                try await Task.sleep(for: .milliseconds(200))
                #expect(desk.browser.pages.count == 2, "signed in by now")

                _ = await desk.source.signOut(accountID: id)
                refused.act(from: controller)
                await desk.expectSoon("the page") { desk.browser.pages.count == 3 && told.count == 3 }
                #expect(desk.source.account(id)?.state == .signedIn)
            }
        }
    }
}
